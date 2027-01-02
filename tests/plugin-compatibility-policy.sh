#!/usr/bin/env bash

set -Eeuo pipefail
repository_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "${repository_root}"
source tests/helpers.sh
mkdir -p tmp
test_root=$(mktemp -d "${repository_root}/tmp/compatibility-policy.XXXXXX")
trap 'rm -rf -- "${test_root}"' EXIT
mkdir -p "${test_root}/bin" "${test_root}/old"
export FAKE_COMPAT_ROOT=${test_root}
export PATH="${test_root}/bin:${PATH}"
expect_failure() {
  local message=$1; shift
  if "$@" >"${test_root}/stdout" 2>"${test_root}/stderr"; then
    echo "expected failure: ${message}" >&2; exit 1
  fi
  grep -Fq "${message}" "${test_root}/stderr"
}

printf 'module old/server\n\ngo 1.24.0\n' >"${test_root}/old/server.go.mod"
printf 'old checksum set\n' >"${test_root}/old/go.sum"
printf 'package main // old probe source\n' >"${test_root}/old/plugin.go"
jq --arg mod "$(sha256sum "${test_root}/old/server.go.mod" | awk '{print $1}')" \
   --arg sum "$(sha256sum "${test_root}/old/go.sum" | awk '{print $1}')" '
  {abi_id, abi} | .abi.go.version="1.24.0" | .abi.rulego_core.version="v0.99.0" |
  .abi.rulego_server.go_mod_sha256=$mod | .abi.rulego_server.go_sum_sha256=$sum
' plugin-abi.lock >"${test_root}/old/manifest.json"
cat >"${test_root}/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
case $1 in
  create) echo fake-container ;;
  cp)
    case $2 in
      *:/abi-manifest.json) name=manifest.json ;;
      *:/opt/rulego/source/server/go.mod) name=server.go.mod ;;
      *:/opt/rulego/source/server/go.sum) name=go.sum ;;
      *:/opt/rulego/source/testdata/plugin/plugin.go) name=plugin.go ;;
      *) exit 2 ;;
    esac
    cp "${FAKE_COMPAT_ROOT}/old/${name}" "$3" ;;
  run)
    if [[ ${@: -1} == -v ]]; then
      printf 'rulego-server %s (built unknown)\n' "${FAKE_CLI_VERSION:-1.1.0}"
    else
      starts=0
      [[ ! -f ${FAKE_COMPAT_ROOT}/starts ]] || starts=$(cat "${FAKE_COMPAT_ROOT}/starts")
      printf '%s\n' "$((starts + 1))" >"${FAKE_COMPAT_ROOT}/starts"
      echo fake-container
    fi ;;
  port) echo '127.0.0.1:12345' ;;
  inspect)
    if [[ $* == *'json .State'* ]]; then
      if [[ -n ${FAKE_RUNTIME_STATE:-} ]]; then
        printf '%s\n' "${FAKE_RUNTIME_STATE}"
      elif [[ -n ${FAKE_NOT_READY:-} ]]; then
        printf '%s\n' '{"Running":false,"Status":"exited","ExitCode":2,"OOMKilled":false}'
      else
        printf '%s\n' '{"Running":true,"Status":"running","ExitCode":0,"OOMKilled":false}'
      fi
    elif [[ $* == *State.Running* ]]; then
      [[ -z ${FAKE_NOT_READY:-} ]] && echo true || echo false
    else echo 1; fi ;;
  logs) printf '%s\n' "${FAKE_LOAD_LOG:-}" ;;
  volume|pull|rm) ;;
  *) exit 2 ;;
esac
EOF
cat >"${test_root}/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
method=GET data='' url=${@: -1}
while (($#)); do
  case $1 in
    -X) method=$2; shift ;;
    --data-binary) data=$2; shift ;;
  esac
  shift
done
stage=before-restart
if [[ -f ${FAKE_COMPAT_ROOT}/starts ]] && (( $(cat "${FAKE_COMPAT_ROOT}/starts") > 1 )); then
  stage=after-restart
fi
if [[ ${url} == */execute/ABI_PROBE ]]; then
  printf 'execute %s\n' "${stage}" >>"${FAKE_COMPAT_ROOT}/probe-calls"
  if [[ ${FAKE_PROBE_OUTPUT_FAILURE:-} == "${stage}" ]]; then echo wrong-output; else printf '%s' "${data^^}"; fi
elif [[ ${url} == */rules/abi-probe ]]; then
  if [[ ${method} == POST ]]; then
    [[ ${FAKE_PROBE_SAVE_FAILURE:-} != 1 ]] || exit 22
    printf 'save\n' >>"${FAKE_COMPAT_ROOT}/probe-calls"
    cp "${data#@}" "${FAKE_COMPAT_ROOT}/saved-probe.json"
  else
    printf 'read %s\n' "${stage}" >>"${FAKE_COMPAT_ROOT}/probe-calls"
    if [[ ${FAKE_PROBE_READBACK_FAILURE:-} == "${stage}" ]]; then
      jq '.metadata.nodes[0].type="wrong"' "${FAKE_COMPAT_ROOT}/saved-probe.json"
    else cat "${FAKE_COMPAT_ROOT}/saved-probe.json"; fi
  fi
elif [[ ${url} == */api/v1/version ]]; then
  printf '{"version":"%s"}\n' "${FAKE_API_VERSION:-1.1.0}"
else
  [[ ${FAKE_NOT_READY:-} != "${stage}" ]] || exit 22
  printf '%s\n' "${FAKE_COMPONENTS}"
fi
EOF
printf '#!/usr/bin/env bash\necho 65532\n' >"${test_root}/bin/ps"
printf '#!/usr/bin/env bash\nexit 0\n' >"${test_root}/bin/readelf"
chmod +x "${test_root}/bin/"*
sdk="ghcr.io/example/sdk@sha256:$(printf 'a%.0s' {1..64})"
abi=$(jq -r .abi_id plugin-abi.lock)
scripts/prepare-compatibility-probe.sh "${sdk}" amd64 "${abi}" "${test_root}/probe"
grep -Fxq 'go 1.24.0' "${test_root}/probe/source/go.mod"
grep -Fxq 'require github.com/rulego/rulego v0.99.0' "${test_root}/probe/source/go.mod"
cmp "${test_root}/old/plugin.go" "${test_root}/probe/source/plugin.go"
cmp "${test_root}/old/go.sum" "${test_root}/probe/source/go.sum"
expect_failure 'manifest identity mismatch' scripts/prepare-compatibility-probe.sh \
  "${sdk}" amd64 abi-wrong "${test_root}/wrong-identity"
printf 'tampered\n' >>"${test_root}/old/go.sum"
expect_failure 'source go.sum mismatch' scripts/prepare-compatibility-probe.sh \
  "${sdk}" amd64 "${abi}" "${test_root}/wrong-sum"

touch "${test_root}/plugin.so"
export FAKE_COMPONENTS='{"nodes":[{"type":"myPlugins/upper"}]}'
PLUGIN_ABI_SERVER_VERSION=1.1.0 scripts/verify-plugin-runtime.sh load image amd64 "${test_root}/plugin.so" \
  >"${test_root}/load.stdout" 2>"${test_root}/load.stderr"
probe_identity="expectation=load arch=amd64 image=image probe=plugin.so sha256=$(sha256sum "${test_root}/plugin.so" | awk '{print $1}') rejection=loader"
for phase in 'start' 'ready stage=before-restart' 'restart' 'ready stage=after-restart' 'pass'; do
  grep -Fxq "runtime-probe phase=${phase} ${probe_identity}" "${test_root}/load.stderr"
done
printf '%s\n' save 'read before-restart' 'execute before-restart' 'read after-restart' \
  'execute after-restart' >"${test_root}/expected-probe-calls"
cmp "${test_root}/expected-probe-calls" "${test_root}/probe-calls"
for stage in before-restart after-restart; do
  rm -f "${test_root}/starts" "${test_root}/saved-probe.json"
  expect_failure "output mismatch ${stage}" env FAKE_PROBE_OUTPUT_FAILURE="${stage}" \
    scripts/verify-plugin-runtime.sh load image amd64 "${test_root}/plugin.so"
done
rm -f "${test_root}/starts" "${test_root}/saved-probe.json"
expect_failure 'definition changed after-restart' env FAKE_PROBE_READBACK_FAILURE=after-restart \
  scripts/verify-plugin-runtime.sh load image amd64 "${test_root}/plugin.so"
rm -f "${test_root}/starts" "${test_root}/saved-probe.json"
expect_failure 'probe save failed' env FAKE_PROBE_SAVE_FAILURE=1 \
  scripts/verify-plugin-runtime.sh load image amd64 "${test_root}/plugin.so"
expect_failure 'CLI version differs' env PLUGIN_ABI_SERVER_VERSION=1.1.0 FAKE_CLI_VERSION=1.0.0 \
  scripts/verify-plugin-runtime.sh load image amd64 "${test_root}/plugin.so"
expect_failure 'API version differs' env PLUGIN_ABI_SERVER_VERSION=1.1.0 FAKE_API_VERSION=1.0.0 \
  scripts/verify-plugin-runtime.sh load image amd64 "${test_root}/plugin.so"
export FAKE_COMPONENTS='{"nodes":[]}'
export PLUGIN_ABI_REJECTION_KIND=go-package
export FAKE_LOAD_LOG='load plugin=probe error=plugin was built with a different version of package runtime'
scripts/verify-plugin-runtime.sh reject image amd64 "${test_root}/plugin.so"
for state in \
  '{"Running":false,"ExitCode":0,"OOMKilled":false}' \
  '{"Running":true,"ExitCode":2,"OOMKilled":false}' \
  '{"Running":true,"ExitCode":0,"OOMKilled":true}' \
  '{"Running":true,"ExitCode":0}' \
  'null'; do
  expect_failure 'requires a running, non-OOM runtime with zero exit code' env \
    FAKE_RUNTIME_STATE="${state}" \
    scripts/verify-plugin-runtime.sh reject image amd64 "${test_root}/plugin.so"
done
for diagnostic in 'fatal error: runtime: no plugin module data' 'panic: runtime abort' 'SIGABRT'; do
  expect_failure 'contains a fatal runtime diagnostic' env \
    FAKE_LOAD_LOG="${FAKE_LOAD_LOG}"$'\n'"${diagnostic}" \
    scripts/verify-plugin-runtime.sh reject image amd64 "${test_root}/plugin.so"
done
# Generic loader rejection retains its existing scope.
PLUGIN_ABI_REJECTION_KIND=loader FAKE_RUNTIME_STATE=null \
  scripts/verify-plugin-runtime.sh reject image amd64 "${test_root}/plugin.so"
export FAKE_LOAD_LOG='load plugin=probe error=permission denied'
expect_failure 'not a Go package/toolchain mismatch' \
  scripts/verify-plugin-runtime.sh reject image amd64 "${test_root}/plugin.so"
export FAKE_COMPONENTS='{"nodes":[{"type":"myPlugins/upper"}]}'
expect_failure 'unexpectedly registered' \
  scripts/verify-plugin-runtime.sh reject image amd64 "${test_root}/plugin.so"

# A fatal loader process exit is a failed check even when rejection is expected.
# The receipt must identify both which bytes were mounted and which startup failed.
cp "${test_root}/plugin.so" "${test_root}/legacy-sdk-probe-amd64.so"
for expectation in load reject; do
  rm -f "${test_root}/starts" "${test_root}/saved-probe.json"
  expect_failure 'RuleGo component API did not become ready' env \
    FAKE_NOT_READY=before-restart FAKE_LOAD_LOG='fatal error: runtime: no plugin module data' \
    scripts/verify-plugin-runtime.sh "${expectation}" image amd64 "${test_root}/legacy-sdk-probe-amd64.so"
  grep -Fq "phase=initial-start outcome=failed expectation=${expectation} arch=amd64 image=image probe=legacy-sdk-probe-amd64.so sha256=" "${test_root}/stderr"
  grep -Fq 'classification=fatal-no-plugin-module-data state={"running":false,"status":"exited","exitCode":2,"oomKilled":false}' "${test_root}/stderr"
  if grep -Fq 'phase=pass' "${test_root}/stderr"; then echo 'fatal exit accepted as rejection' >&2; exit 1; fi
done
rm -f "${test_root}/starts" "${test_root}/saved-probe.json"
expect_failure 'RuleGo component API did not become ready after runtime restart' env \
  FAKE_LOAD_LOG='' FAKE_NOT_READY=after-restart \
  scripts/verify-plugin-runtime.sh load image amd64 "${test_root}/plugin.so"
grep -Fq 'phase=restart-start outcome=failed expectation=load' "${test_root}/stderr"
grep -Fq 'classification=unclassified' "${test_root}/stderr"
for classification in go-package loader; do
  diagnostic='load plugin=probe error=permission denied'
  if [[ ${classification} == go-package ]]; then
    diagnostic='load plugin=probe error=plugin was built with a different version of package runtime'
  fi
  rm -f "${test_root}/starts"
  expect_failure 'RuleGo component API did not become ready' env \
    FAKE_NOT_READY=before-restart FAKE_LOAD_LOG="${diagnostic}" \
    scripts/verify-plugin-runtime.sh reject image amd64 "${test_root}/plugin.so"
  grep -Fq "classification=${classification} " "${test_root}/stderr"
done

# An incompatible declaration is supported only by the pinned predecessor
# manifest and a different compiler contract. It is not a runtime observation.
previous_abi=abi-$(printf 'a%.0s' {1..64})
candidate_go=$(jq -r '.abi.go.version' plugin-abi.lock)
jq --arg abi "${previous_abi}" '.abi_id=$abi' "${test_root}/old/manifest.json" >"${test_root}/predecessor.json"
policy_check() {
  bash -c 'source scripts/lib.sh; assert_previous_sdk_policy "$@"' -- "$@"
}
policy_check incompatible "${test_root}/predecessor.json" "${previous_abi}" "${abi}" "${candidate_go}"
policy_check load "${test_root}/predecessor.json" "${previous_abi}" "${abi}" "${candidate_go}"
expect_failure 'manifest identity differs from pinned ABI' policy_check incompatible \
  "${test_root}/predecessor.json" "${abi}" "${abi}" "${candidate_go}"
expect_failure 'requires different ABI and Go toolchain' policy_check incompatible \
  "${test_root}/predecessor.json" "${previous_abi}" "${previous_abi}" "${candidate_go}"
jq --arg go "${candidate_go}" '.abi.go.version=$go' "${test_root}/predecessor.json" >"${test_root}/same-go.json"
expect_failure 'requires different ABI and Go toolchain' policy_check incompatible \
  "${test_root}/same-go.json" "${previous_abi}" "${abi}" "${candidate_go}"
policy_check load "${test_root}/same-go.json" "${previous_abi}" "${abi}" "${candidate_go}"
for invalid_go in 'null' '""' '"1.26"'; do
  jq --argjson go "${invalid_go}" '.abi.go.version=$go' "${test_root}/predecessor.json" >"${test_root}/invalid-go.json"
  expect_failure 'manifest has no valid Go toolchain version' policy_check incompatible \
    "${test_root}/invalid-go.json" "${previous_abi}" "${abi}" "${candidate_go}"
done
expect_failure 'candidate has no valid Go toolchain version' policy_check incompatible \
  "${test_root}/predecessor.json" "${previous_abi}" "${abi}" ''
expect_failure 'expectation must be load, incompatible or reject' policy_check unknown \
  "${test_root}/predecessor.json" "${previous_abi}" "${abi}" "${candidate_go}"
policy_check reject "${test_root}/same-go.json" "${previous_abi}" "${abi}" "${candidate_go}"
expect_failure 'requires different ABI and the same Go toolchain' policy_check reject \
  "${test_root}/same-go.json" "${previous_abi}" "${previous_abi}" "${candidate_go}"
expect_failure 'requires different ABI and the same Go toolchain' policy_check reject \
  "${test_root}/predecessor.json" "${previous_abi}" "${abi}" "${candidate_go}"

# Declared policy is mandatory and cannot silently default to a successful load.
for expectation in load incompatible reject; do
  jq --arg value "${expectation}" '.distribution.compatibility.previous_sdk_expectation=$value' \
    plugin-abi.lock >"${test_root}/policy.json"
  PLUGIN_ABI_LOCK="${test_root}/policy.json" scripts/plugin-abi.sh render compatibility-sdk amd64 |
    jq -e --arg value "${expectation}" '.expectation == $value' >/dev/null
done
for expectation in unknown fatal-no-plugin-module-data; do
  jq --arg value "${expectation}" '.distribution.compatibility.previous_sdk_expectation=$value' \
    plugin-abi.lock >"${test_root}/policy.json"
  expect_failure 'schema or values are invalid' env PLUGIN_ABI_LOCK="${test_root}/policy.json" \
    scripts/plugin-abi.sh validate --candidate
done
jq 'del(.distribution.compatibility.previous_sdk_expectation)' plugin-abi.lock >"${test_root}/policy.json"
expect_failure 'schema or values are invalid' env PLUGIN_ABI_LOCK="${test_root}/policy.json" \
  scripts/plugin-abi.sh validate --candidate

# A wrong version value and non-deterministic build flags fail even after identities
# are refreshed, so stale-hash rejection cannot mask the semantic assertion.
jq '.abi.build.host_ldflags=["-X",("github.com/rulego/rulego/server/internal/constants.ServerVersion=" +
  (.abi.rulego_server.release_version | ltrimstr("v")))]' \
  plugin-abi.lock >"${test_root}/version.json"
refresh_identity "${test_root}/version.json"
PLUGIN_ABI_LOCK="${test_root}/version.json" scripts/plugin-abi.sh validate --candidate
for flags in '["-X","github.com/rulego/rulego/server/internal/constants.ServerVersion=9.9.9"]' \
             '["-X","main.BuildTime=now"]'; do
  jq --argjson flags "${flags}" '.abi.build.host_ldflags=$flags' plugin-abi.lock >"${test_root}/version.json"
  refresh_identity "${test_root}/version.json"
  expect_failure 'schema or values are invalid' env PLUGIN_ABI_LOCK="${test_root}/version.json" \
    scripts/plugin-abi.sh validate --candidate
done
echo 'Previous-contract source, version and compatibility policy passed'
