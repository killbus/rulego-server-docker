#!/usr/bin/env bash

set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd -- "${script_dir}/.." && pwd)
# shellcheck source=scripts/lib.sh
source "${script_dir}/lib.sh"

require_command docker jq curl readelf sha256sum

runtime_failure() {
  local phase=$1 identity=$2 container=$3 work=$4 classification=unclassified state
  docker logs "${container}" >"${work}/failure.log" 2>&1 || true
  if grep -Fq 'fatal error: runtime: no plugin module data' "${work}/failure.log"; then
    classification=fatal-no-plugin-module-data
  elif grep -Fq 'fatal error:' "${work}/failure.log"; then
    classification=runtime-fatal
  elif grep -Fq 'plugin was built with a different version of package' "${work}/failure.log"; then
    classification=go-package
  elif grep -Eqi 'load plugin=.*error=' "${work}/failure.log"; then
    classification=loader
  fi
  state=$(docker inspect --format '{{json .State}}' "${container}" |
    jq -c '{running:.Running,status:.Status,exitCode:.ExitCode,oomKilled:.OOMKilled}') || state=unavailable
  log "runtime-probe phase=${phase} outcome=failed ${identity} classification=${classification} state=${state}"
  cat "${work}/failure.log" >&2
}

runtime_probe() {
  local port=$1 work=$2 stage=$3 result
  local route="http://127.0.0.1:${port}/api/v1/rules/abi-probe"
  if [[ ${stage} == before-restart ]]; then
    cat >"${work}/probe.json" <<'EOF'
{
  "ruleChain": {"id": "abi-probe", "name": "ABI execution probe", "root": true},
  "metadata": {
    "firstNodeIndex": 0,
    "nodes": [
      {"id": "upper", "type": "myPlugins/upper", "configuration": {}},
      {"id": "end", "type": "end", "configuration": {}}
    ],
    "connections": [{"fromId": "upper", "toId": "end", "type": "Success"}]
  }
}
EOF
    curl --fail --silent --show-error --max-time 10 -X POST \
      -H 'Content-Type: application/json' --data-binary "@${work}/probe.json" \
      "${route}" >/dev/null || die 'ABI probe save failed'
  fi
  # Read the persisted definition again after restart, without saving it again.
  curl --fail --silent --show-error --max-time 10 "${route}" >"${work}/probe-readback.json" \
    || die "ABI probe read-back failed ${stage}"
  jq -e --slurpfile expected "${work}/probe.json" '
    .ruleChain.id == $expected[0].ruleChain.id and
    .metadata.firstNodeIndex == $expected[0].metadata.firstNodeIndex and
    (.metadata.nodes | map({id, type, configuration})) == $expected[0].metadata.nodes and
    .metadata.connections == $expected[0].metadata.connections
  ' "${work}/probe-readback.json" >/dev/null || die "ABI probe definition changed ${stage}"
  result=$(curl --fail --silent --show-error --max-time 10 -X POST \
    -H 'Content-Type: text/plain' --data-binary "abi probe ${stage} 42" \
    "${route}/execute/ABI_PROBE") || die "ABI probe execution failed ${stage}"
  [[ ${result} == "ABI PROBE ${stage^^} 42" ]] || die "ABI probe output mismatch ${stage}"
}

runtime_load() {
  local expectation=${1:?load expectation is required}
  local image=${2:?runtime image is required}
  local arch=${3:?architecture is required}
  local plugin=${4:?plugin file is required}
  [[ ${expectation} == load || ${expectation} == reject ]] \
    || die 'load expectation must be load or reject'
  [[ -f ${plugin} ]] || die "plugin not found: ${plugin}"

  local work container volume port response process_pid process_uid process_gid
  local expected_version=${PLUGIN_ABI_SERVER_VERSION:-} rejection=${PLUGIN_ABI_REJECTION_KIND:-loader}
  [[ ${rejection} == loader || ${rejection} == go-package ]] || die 'unknown rejection kind'
  local identity
  identity="expectation=${expectation} arch=${arch} image=${image} probe=$(basename -- "${plugin}") sha256=$(sha256_file "${plugin}") rejection=${rejection}"
  log "runtime-probe phase=start ${identity}"
  mkdir -p "${repository_root}/tmp"
  work=$(mktemp -d "${repository_root}/tmp/plugin-runtime.XXXXXX")
  container="rulego-plugin-${arch}-$$"
  volume="rulego-plugin-data-${arch}-$$"
  trap 'docker rm -f "${container}" >/dev/null 2>&1 || true; docker volume rm -f "${volume}" >/dev/null 2>&1 || true; rm -rf -- "${work}"' RETURN
  mkdir -p "${work}/plugins"
  cp -- "${plugin}" "${work}/plugins/plugin.so"
  docker volume create "${volume}" >/dev/null
  retry_command 4 2 docker pull --platform "linux/${arch}" "${image}" >/dev/null
  if [[ -n ${expected_version} ]]; then
    [[ $(docker run --rm --platform "linux/${arch}" "${image}" -v) == \
       "rulego-server ${expected_version} (built unknown)" ]] || die 'runtime CLI version differs from the lock'
  fi
  docker run -d --platform "linux/${arch}" --name "${container}" -p 127.0.0.1::9090 \
    --mount "type=volume,source=${volume},target=/app/data" \
    --mount "type=bind,source=${work}/plugins,target=/app/data/plugins,readonly" "${image}" >/dev/null
  port=$(docker port "${container}" 9090/tcp | sed -n 's/.*://p' | head -1)
  [[ ${port} =~ ^[0-9]+$ ]] || die 'runtime did not publish port 9090'
  response=${work}/components.json
  for _ in $(seq 1 100); do
    if curl --fail --silent "http://127.0.0.1:${port}/api/v1/components" >"${response}"; then break; fi
    if [[ $(docker inspect -f '{{.State.Running}}' "${container}") != true ]]; then break; fi
    sleep 0.2
  done
  [[ -s ${response} ]] || {
    runtime_failure initial-start "${identity}" "${container}" "${work}"
    die 'RuleGo component API did not become ready'
  }
  log "runtime-probe phase=ready stage=before-restart ${identity}"
  process_pid=$(docker inspect --format '{{.State.Pid}}' "${container}")
  process_uid=$(ps -o uid= -p "${process_pid}" | awk '{print $1}')
  process_gid=$(ps -o gid= -p "${process_pid}" | awk '{print $1}')
  [[ ${process_uid} == 65532 && ${process_gid} == 65532 ]] || die 'runtime process identity is not UID/GID 65532:65532'
  if [[ -n ${expected_version} ]]; then
    curl --fail --silent "http://127.0.0.1:${port}/api/v1/version" |
      jq -e --arg version "${expected_version}" '.version == $version' >/dev/null ||
      die 'runtime API version differs from the lock'
  fi

  if [[ ${expectation} == load ]]; then
    jq -e '.nodes | any(.type == "myPlugins/upper")' "${response}" >/dev/null \
      || { runtime_failure initial-registration "${identity}" "${container}" "${work}"; die 'ABI probe did not register'; }
    if docker logs "${container}" 2>&1 | grep -Eqi 'load plugin=.*error='; then
      die 'runtime logged a plugin load error for the ABI probe'
    fi
    runtime_probe "${port}" "${work}" before-restart
    log "runtime-probe phase=restart ${identity}"
    docker rm -f "${container}" >/dev/null
    docker run -d --platform "linux/${arch}" --name "${container}" -p 127.0.0.1::9090 \
      --mount "type=volume,source=${volume},target=/app/data" \
      --mount "type=bind,source=${work}/plugins,target=/app/data/plugins,readonly" "${image}" >/dev/null
    port=$(docker port "${container}" 9090/tcp | sed -n 's/.*://p' | head -1)
    : >"${response}"
    for _ in $(seq 1 100); do
      if curl --fail --silent "http://127.0.0.1:${port}/api/v1/components" >"${response}"; then break; fi
      if [[ $(docker inspect -f '{{.State.Running}}' "${container}") != true ]]; then break; fi
      sleep 0.2
    done
    [[ -s ${response} ]] || {
      runtime_failure restart-start "${identity}" "${container}" "${work}"
      die 'RuleGo component API did not become ready after runtime restart'
    }
    log "runtime-probe phase=ready stage=after-restart ${identity}"
    jq -e '.nodes | any(.type == "myPlugins/upper")' "${response}" >/dev/null \
      || { runtime_failure restart-registration "${identity}" "${container}" "${work}"; die 'ABI probe did not register after runtime restart'; }
    if docker logs "${container}" 2>&1 | grep -Eqi 'load plugin=.*error='; then
      die 'runtime logged a plugin load error after restart'
    fi
    runtime_probe "${port}" "${work}" after-restart
  else
    jq -e '(.nodes | any(.type == "myPlugins/upper")) | not' "${response}" >/dev/null \
      || die 'incompatible ABI probe unexpectedly registered'
    docker logs "${container}" >"${work}/runtime.log" 2>&1
    grep -Eqi 'load plugin=.*error=' "${work}/runtime.log" \
      || die 'incompatible ABI probe was not rejected with a loader diagnostic'
    if [[ ${rejection} == go-package ]]; then
      local rejection_state
      rejection_state=$(docker inspect --format '{{json .State}}' "${container}")
      jq -e '.Running == true and .ExitCode == 0 and .OOMKilled == false' \
        <<<"${rejection_state}" >/dev/null ||
        die 'previous SDK probe rejection requires a running, non-OOM runtime with zero exit code'
      if grep -Eqi 'fatal error:|(^|[[:space:]])panic:|SIG(ABRT|SEGV|BUS|ILL)|runtime:.*abort|signal: aborted' "${work}/runtime.log"; then
        die 'previous SDK probe rejection contains a fatal runtime diagnostic'
      fi
      grep -Eqi 'plugin was built with a different version of package' "${work}/runtime.log" ||
        die 'previous SDK probe rejection was not a Go package/toolchain mismatch'
    fi
  fi
  log "runtime-probe phase=pass ${identity}"
}

runtime_component() {
  local expectation=${1:?component expectation is required}
  local image=${2:?runtime image is required}
  local arch=${3:?architecture is required}
  local component_type=${4:?component type is required}
  [[ ${expectation} == present || ${expectation} == absent ]] \
    || die 'component expectation must be present or absent'

  local work container port response
  mkdir -p "${repository_root}/tmp"
  work=$(mktemp -d "${repository_root}/tmp/plugin-components.XXXXXX")
  container="rulego-components-${arch}-$$"
  trap 'docker rm -f "${container}" >/dev/null 2>&1 || true; rm -rf -- "${work}"' RETURN
  retry_command 4 2 docker pull --platform "linux/${arch}" "${image}" >/dev/null
  docker run -d --platform "linux/${arch}" --name "${container}" -p 127.0.0.1::9090 \
    "${image}" >/dev/null
  port=$(docker port "${container}" 9090/tcp | sed -n 's/.*://p' | head -1)
  [[ ${port} =~ ^[0-9]+$ ]] || die 'runtime did not publish port 9090'
  response=${work}/components.json
  for _ in $(seq 1 100); do
    if curl --fail --silent "http://127.0.0.1:${port}/api/v1/components" >"${response}"; then break; fi
    if [[ $(docker inspect -f '{{.State.Running}}' "${container}") != true ]]; then break; fi
    sleep 0.2
  done
  [[ -s ${response} ]] \
    || { docker logs "${container}" >&2; die 'RuleGo component API did not become ready'; }

  if [[ ${expectation} == present ]]; then
    jq -e --arg type "${component_type}" '.nodes | any(.type == $type)' "${response}" >/dev/null \
      || die "required runtime component is missing: ${component_type}"
  else
    jq -e --arg type "${component_type}" '(.nodes | any(.type == $type)) | not' "${response}" >/dev/null \
      || die "unexpected runtime component is present: ${component_type}"
  fi
}

runtime_filesystem() {
  local image=${1:?runtime image is required}
  local arch=${2:?architecture is required}
  local manifest_path expected_manifest build_json libc_minimum work container interpreter libc
  manifest_path=$("${script_dir}/plugin-abi.sh" render ci | jq -er '.manifest_path')
  expected_manifest=$("${script_dir}/plugin-abi.sh" render manifest)
  build_json=$("${script_dir}/plugin-abi.sh" render build "${arch}")
  libc_minimum=$(jq -er '.native.minimum_version' <<<"${build_json}")
  mkdir -p "${repository_root}/tmp"
  work=$(mktemp -d "${repository_root}/tmp/plugin-rootfs.XXXXXX")
  container="rulego-rootfs-${arch}-$$"
  trap 'docker rm -f "${container}" >/dev/null 2>&1 || true; rm -rf -- "${work}"' RETURN
  retry_command 4 2 docker pull --platform "linux/${arch}" "${image}" >/dev/null
  container=$(docker create --platform "linux/${arch}" "${image}")
  docker export "${container}" | tar -C "${work}" -xf -

  [[ -x ${work}/app/rulego-server && -f ${work}/app/config.conf && -f ${work}/app/node_pool.json ]]
  [[ -d ${work}/app/data && -f ${work}/app/editor/index.html ]]
  [[ -f ${work}${manifest_path} ]] || die 'runtime ABI manifest is missing'
  [[ $(jq -S -c . "${work}${manifest_path}") == "${expected_manifest}" ]] || die 'runtime ABI manifest differs from the lock'
  [[ -z $(find "${work}/app/data/plugins" -type f -name '*.so' -print 2>/dev/null) ]] || die 'runtime bundles a business plugin'
  if find "${work}" \( -path '*/go/pkg/mod/*' -o -path '*/.cache/go-build/*' -o -path '*/opt/rulego/source/*' \) -print -quit | grep -q .; then
    die 'runtime contains source or Go build cache paths'
  fi
  for forbidden in go gcc g++ cc c++ ld git make bash sh; do
    if find "${work}" -type f -perm /111 -name "${forbidden}" -print -quit | grep -q .; then
      die "runtime contains forbidden executable: ${forbidden}"
    fi
  done

  interpreter=$(readelf -l "${work}/app/rulego-server" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p')
  [[ -n ${interpreter} && -e ${work}${interpreter} ]] || die 'runtime dynamic loader is missing'
  assert_elf_glibc_max "${work}/app/rulego-server" "${libc_minimum}"
  while IFS= read -r needed; do
    find "${work}" -type f -name "${needed}" -print -quit | grep -q . || die "runtime library is missing: ${needed}"
  done < <(readelf -d "${work}/app/rulego-server" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
  libc=$(find "${work}" -type f -name 'libc.so.6' -print -quit)
  [[ -n ${libc} ]] || die 'runtime glibc is missing'
  readelf --version-info "${libc}" | grep -Fq "GLIBC_${libc_minimum}" \
    || die "runtime glibc does not provide GLIBC_${libc_minimum}"

  [[ $(docker image inspect "${image}" --format '{{.Config.User}}') == 65532:65532 ]]
  [[ $(docker image inspect "${image}" --format '{{.Config.WorkingDir}}') == /app ]]
  [[ $(docker image inspect "${image}" --format '{{json .Config.Entrypoint}}') == '["/app/rulego-server"]' ]]
  [[ $(docker image inspect "${image}" --format '{{json .Config.Cmd}}') == '["-c","/app/config.conf"]' ]]
  docker image inspect "${image}" --format '{{.Size}}'
}

missing_libc() {
  local image=${1:?runtime image is required}
  local arch=${2:?architecture is required}
  local work container imported status
  mkdir -p "${repository_root}/tmp"
  work=$(mktemp -d "${repository_root}/tmp/plugin-no-libc.XXXXXX")
  container="rulego-no-libc-${arch}-$$"
  imported="rulego-no-libc:${arch}-$$"
  trap 'docker rm -f "${container}" >/dev/null 2>&1 || true; docker image rm -f "${imported}" >/dev/null 2>&1 || true; rm -rf -- "${work}"' RETURN
  container=$(docker create --platform "linux/${arch}" "${image}")
  mkdir -p "${work}/root/app"
  docker cp "${container}:/app/rulego-server" "${work}/root/app/rulego-server"
  docker rm "${container}" >/dev/null
  container=
  readelf -l "${work}/root/app/rulego-server" | grep -F 'Requesting program interpreter' >"${work}/interpreter.txt"
  tar -C "${work}/root" -cf - . | docker import --platform "linux/${arch}" - "${imported}" >/dev/null
  set +e
  docker run --rm --platform "linux/${arch}" "${imported}" /app/rulego-server >"${work}/stdout" 2>"${work}/stderr"
  status=$?
  set -e
  ((status != 0)) || die 'host unexpectedly started without its libc closure'
  grep -Eqi 'no such file|not found|failed to open|exec format' "${work}/stderr" \
    || { cat "${work}/stderr" >&2; die 'missing-libc failure had no loader diagnostic'; }
}

case ${1:-} in
  load)
    [[ $# == 4 ]] || die 'usage: verify-plugin-runtime.sh load <image> <arch> <plugin>'
    runtime_load load "$2" "$3" "$4"
    ;;
  reject)
    [[ $# == 4 ]] || die 'usage: verify-plugin-runtime.sh reject <image> <arch> <plugin>'
    runtime_load reject "$2" "$3" "$4"
    ;;
  component)
    [[ $# == 5 ]] \
      || die 'usage: verify-plugin-runtime.sh component <image> <arch> <present|absent> <component-type>'
    runtime_component "$4" "$2" "$3" "$5"
    ;;
  filesystem)
    [[ $# == 3 ]] || die 'usage: verify-plugin-runtime.sh filesystem <image> <arch>'
    runtime_filesystem "$2" "$3"
    ;;
  missing-libc)
    [[ $# == 3 ]] || die 'usage: verify-plugin-runtime.sh missing-libc <image> <arch>'
    missing_libc "$2" "$3"
    ;;
  *) die 'usage: verify-plugin-runtime.sh <load|reject|component|filesystem|missing-libc> ...' ;;
esac
