#!/usr/bin/env bash

set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd -- "${script_dir}/.." && pwd)
# shellcheck source=scripts/lib.sh
source "${script_dir}/lib.sh"

[[ ${GITHUB_ACTIONS:-} == true ]] || die 'Plugin ABI image builds run only in GitHub Actions'
[[ $# == 1 ]] || die 'usage: scripts/plugin-abi-build.sh <amd64|arm64>'
arch=$1
build_json=$("${script_dir}/plugin-abi.sh" render build "${arch}")
ci_json=$("${script_dir}/plugin-abi.sh" render ci)
require_command docker jq curl readelf sha256sum

platform=$(jq -er '.target.platform' <<<"${build_json}")
sdk_base=$(jq -er '.native.sdk_base' <<<"${build_json}")
runtime_base=$(jq -er '.native.runtime_base' <<<"${build_json}")
manifest_path=$(jq -er '.manifest_path' <<<"${build_json}")
reproducible_epoch=$(jq -er '.reproducible_epoch' <<<"${build_json}")
abi_id=$(jq -er '.abi_id' <<<"${build_json}")
lock_digest=$(jq -er '.lock_digest' <<<"${build_json}")
abi_manifest_digest=$(jq -er '.abi_manifest_digest' <<<"${build_json}")
libc_minimum=$(jq -er '.native.minimum_version' <<<"${build_json}")
stage=${PLUGIN_ABI_STAGE:-false}
publish=${PLUGIN_ABI_PUBLISH:-false}
[[ ${stage} == true || ${stage} == false ]] || die 'PLUGIN_ABI_STAGE must be true or false'
[[ ${publish} == true || ${publish} == false ]] || die 'PLUGIN_ABI_PUBLISH must be true or false'
[[ ${publish} != true || ${stage} == true ]] ||
  die 'PLUGIN_ABI_PUBLISH=true also requires PLUGIN_ABI_STAGE=true'
# Staging writes are commit-qualified, so they exercise the real publication
# path while release.state=measurement still forbids public tag rendering.
if [[ ${publish} == true ]]; then
  "${script_dir}/plugin-abi.sh" validate --release
fi

work=${repository_root}/tmp/plugin-abi-${arch}
[[ ${work} == "${repository_root}/tmp/plugin-abi-${arch}" ]] || die 'unsafe Plugin ABI work path'
rm -rf -- "${work}"
mkdir -p "${work}"
export TMPDIR=${work}/tmp
mkdir -p "${TMPDIR}"

registry_name=plugin-abi-registry-${arch}-${GITHUB_RUN_ID:-$$}
trap 'docker rm -f "${registry_name}" >/dev/null 2>&1 || true' EXIT
docker run -d --name "${registry_name}" --network host \
  registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373 >/dev/null

PLUGIN_ABI_TMP_ROOT=${work} \
PLUGIN_ABI_BUILD_ROOT=${work} \
PLUGIN_ABI_GO_IMAGE=${sdk_base} \
  "${script_dir}/prepare-plugin-abi.sh" "${arch}"
context=${work}/plugin-abi

probe_source=${work}/abi-probe
mkdir -p "${probe_source}"
cp -- "${context}/stage-root/opt/rulego/source/testdata/plugin/plugin.go" "${probe_source}/"
cp -- "${context}/stage-root/opt/rulego/source/server/go.sum" "${probe_source}/go.sum"
printf 'module example.com/rulego-abi-probe\n\ngo %s\n\nrequire %s %s\n' \
  "$(jq -er '.go.version' <<<"${build_json}")" \
  "$(jq -er '.rulego_core.module' <<<"${build_json}")" \
  "$(jq -er '.rulego_core.version' <<<"${build_json}")" >"${probe_source}/go.mod"

packaging_revision=${GITHUB_SHA:?GITHUB_SHA is required}
[[ ${packaging_revision} =~ ^[0-9a-f]{40}$ ]] || die 'GITHUB_SHA must be a full lowercase commit revision'
# This value qualifies staging tag names and the release record only. It must not reach image
# bytes: a per-commit label moves the child digest of every artifact, which makes an unchanged
# contract impossible to republish. See `render metadata` in scripts/plugin-abi.sh.

label_args() {
  local variant=$1 host_id=${2:-} label
  local -a args=("${variant}" "${arch}")
  [[ -z ${host_id} ]] || args+=("${host_id}")
  IMAGE_LABELS=()
  while IFS= read -r label; do IMAGE_LABELS+=(--label "${label}"); done < <(
    "${script_dir}/plugin-abi.sh" render metadata "${args[@]}" |
      jq -r 'to_entries[] | "\(.key)=\(.value)"'
  )
}

inspect_native() {
  local reference=$1 output=$2
  docker buildx imagetools inspect "${reference}" --format '{{json .Manifest}}' >"${output}"
  jq -e --arg arch "${arch}" '
    (.digest | test("^sha256:[0-9a-f]{64}$")) and
    ([.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch)] | length == 1) and
    ([.manifests[] | select(.platform.os == "unknown" and .platform.architecture == "unknown" and
      .annotations["vnd.docker.reference.type"] == "attestation-manifest")] | length == 1)
  ' "${output}" >/dev/null || die "invalid native image index: ${reference}"
}

# Rebuild one image from the same staged context and report the linux/<arch>
# child digest of the result. --no-cache is not an optimization: measured on
# buildkit v0.33.1, a second build inside one builder replays the cached RUN
# layer without re-running it, so a warm recheck compares the same bytes and
# passes even when the recipe is unpinned. Only the image child is compared,
# because the attestation member carries the invocation identity and moves on
# every build by design.
reproduce_recheck() {
  local repository=$1 variant=$2 host_id=$3 dockerfile=$4 context_dir=$5
  shift 5
  # The label is derived from the repository rather than passed in, because a
  # mis-ordered argument here writes log and metadata paths outside ${work}:
  # the first version of this helper took a label, a caller passed the
  # repository, and the redirect silently landed on localhost:5000/. A value
  # that cannot be supplied wrongly is the fix, not a test for the mistake.
  local label=${repository##*/}
  local recheck=${repository}:recheck
  # Labels are recomputed for this variant instead of reusing whatever the
  # caller left in IMAGE_LABELS: they live in the image config, so inheriting
  # them by accident would make a correctly reproducing recipe look
  # irreproducible.
  label_args "${variant}" "${host_id}"
  env SOURCE_DATE_EPOCH="${reproducible_epoch}" \
    docker buildx build --no-cache --file "${dockerfile}" --platform "${platform}" \
    "$@" "${IMAGE_LABELS[@]}" --provenance=mode=max --sbom=true \
    --metadata-file "${work}/${label}-recheck-build.json" \
    --output "type=registry,name=${recheck}" "${context_dir}" \
    >"${work}/${label}-recheck-build.log" 2>&1 ||
    { tail -n 25 "${work}/${label}-recheck-build.log" >&2; die "${label} reproducibility recheck failed to build"; }
  inspect_native "${recheck}" "${work}/${label}-recheck-index.json"
  jq -er --arg arch "${arch}" \
    '.manifests[] | select(.platform.os=="linux" and .platform.architecture==$arch) | .digest' \
    "${work}/${label}-recheck-index.json"
}


sdk_repository=localhost:5000/plugin-sdk-${arch}
sdk_staging=''
if [[ ${stage} == true ]]; then
  owner=${GITHUB_REPOSITORY_OWNER:?GITHUB_REPOSITORY_OWNER is required}
  owner=${owner,,}
  sdk_image=$(jq -er '.sdk_image' <<<"${ci_json}")
  runtime_image=$(jq -er '.runtime_image' <<<"${ci_json}")
  sdk_staging="ghcr.io/${owner}/${sdk_image}:staging-${packaging_revision}-${arch}"
fi

label_args plugin-sdk
# SOURCE_DATE_EPOCH pins the config created timestamp and every instruction
# timestamp, so a rebuild of unchanged content yields the same child digest.
env SOURCE_DATE_EPOCH="${reproducible_epoch}" \
  docker buildx build --file "${repository_root}/Dockerfile.plugin-sdk" --platform "${platform}" \
  --build-arg "SDK_BASE=${sdk_base}" --build-arg "ABI_MANIFEST_PATH=${manifest_path}" \
  "${IMAGE_LABELS[@]}" --provenance=mode=max --sbom=true \
  --metadata-file "${work}/sdk-build.json" \
  --output "type=registry,name=${sdk_repository}:candidate" "${context}"
inspect_native "${sdk_repository}:candidate" "${work}/sdk-index.json"
sdk_index=$(jq -er '.digest' "${work}/sdk-index.json")
sdk_child=$(jq -er --arg arch "${arch}" '.manifests[] | select(.platform.os=="linux" and .platform.architecture==$arch) | .digest' "${work}/sdk-index.json")
sdk_ref=${sdk_repository}@${sdk_child}

# The identity claim of this pipeline is that the SDK child digest is a
# function of the lock alone. It is checked here, on the infrastructure that
# produces it, and before the image is consumed or staged: a recipe that
# re-opened the transparency log or let a verifier write dated telemetry into
# the image used to pass every offline guard and only move the digest on a
# real runner, so the gate that catches that class must run on that class of
# machine. A mismatch stops the job before anything reaches GHCR.
sdk_recheck=$(reproduce_recheck "${sdk_repository}" plugin-sdk '' \
  "${repository_root}/Dockerfile.plugin-sdk" "${context}" \
  --build-arg "SDK_BASE=${sdk_base}" --build-arg "ABI_MANIFEST_PATH=${manifest_path}")
[[ ${sdk_recheck} == "${sdk_child}" ]] ||
  die "${arch} SDK child digest is not reproducible: ${sdk_child} then ${sdk_recheck}"
log "${arch} SDK child digest reproduced: ${sdk_child}"

mkdir -p "${work}/sdk-output"
chmod 0777 "${work}/sdk-output"
docker run --rm --platform "${platform}" \
  --volume "${probe_source}:/workspace:ro" --volume "${work}/sdk-output:/output" \
  "${sdk_ref}" . "/output/sdk-probe-${arch}.so"
jq -e --arg abi "${abi_id}" --arg platform "${platform}" --arg manifest "${abi_manifest_digest}" \
  '.abi_id==$abi and .platform==$platform and .abi_manifest_digest==$manifest' \
  "${work}/sdk-output/sdk-probe-${arch}.so.abi.json" >/dev/null
docker run --rm --platform "${platform}" --entrypoint go \
  --volume "${work}/sdk-output:/output:ro" "${sdk_ref}" \
  version -m "/output/sdk-probe-${arch}.so" >"${work}/sdk-probe.buildinfo"
grep -Fq "go$(jq -er '.go.version' <<<"${build_json}")" "${work}/sdk-probe.buildinfo"

assert_elf_glibc_max "${work}/sdk-output/sdk-probe-${arch}.so" "${libc_minimum}"

compatibility_json=$("${script_dir}/plugin-abi.sh" render compatibility-sdk "${arch}")
legacy_abi_id=$(jq -er '.abi_id' <<<"${compatibility_json}")
legacy_sdk_index=$(jq -er '.index_digest' <<<"${compatibility_json}")
legacy_sdk_child=$(jq -er '.child_digest' <<<"${compatibility_json}")
legacy_sdk_ref=$(jq -er '.reference' <<<"${compatibility_json}")
legacy_expectation=$(jq -er '.expectation' <<<"${compatibility_json}")
legacy_runtime_ref=$(jq -er '.runtime.reference' <<<"${compatibility_json}")
legacy_runtime_index=$(jq -er '.runtime.index_reference' <<<"${compatibility_json}")
docker buildx imagetools inspect "${legacy_runtime_index}" --format '{{json .Manifest}}' >"${work}/legacy-runtime-index.json"
jq -e --arg arch "${arch}" --argjson expected "$(jq '.runtime' <<<"${compatibility_json}")" '
  .digest == $expected.index_digest and
  [.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch) | .digest] == [$expected.child_digest]
' "${work}/legacy-runtime-index.json" >/dev/null || die 'previous runtime platform digest mismatch'
retry_command 4 2 docker pull --platform "${platform}" "${legacy_runtime_ref}" >/dev/null
docker image inspect "${legacy_runtime_ref}" --format '{{json .Config.Labels}}' |
  jq -e --arg abi "${legacy_abi_id}" '."io.rulego.abi.id" == $abi' >/dev/null ||
  die 'previous runtime does not identify the previous SDK ABI'
"${script_dir}/prepare-compatibility-probe.sh" "${legacy_sdk_ref}" "${arch}" "${legacy_abi_id}" "${work}/legacy-probe"
candidate_go=$(jq -er '.go.version' <<<"${build_json}")
assert_previous_sdk_policy "${legacy_expectation}" "${work}/legacy-probe/manifest.json" \
  "${legacy_abi_id}" "${abi_id}" "${candidate_go}"
legacy_go=$(jq -er '.abi.go.version' "${work}/legacy-probe/manifest.json")
docker run --rm --platform "${platform}" \
  --volume "${work}/legacy-probe/source:/workspace:ro" --volume "${work}/sdk-output:/output" \
  "${legacy_sdk_ref}" . "/output/legacy-sdk-probe-${arch}.so"
jq -e --arg abi "${legacy_abi_id}" --arg platform "${platform}" \
  '.abi_id==$abi and .platform==$platform' \
  "${work}/sdk-output/legacy-sdk-probe-${arch}.so.abi.json" >/dev/null
assert_elf_glibc_max "${work}/sdk-output/legacy-sdk-probe-${arch}.so" \
  "$(jq -er '.abi.native.minimum_version' "${work}/legacy-probe/manifest.json")"
# The previous SDK/runtime remains a positive control regardless of whether
# this candidate supports loading plugins from that generation.
"${script_dir}/verify-plugin-runtime.sh" load "${legacy_runtime_ref}" "${arch}" "${work}/sdk-output/legacy-sdk-probe-${arch}.so"

cp -- "${work}/sdk-output/sdk-probe-${arch}.so" "${work}/wrong-arch.so"
if [[ ${arch} == amd64 ]]; then
  printf '\267\000' | dd of="${work}/wrong-arch.so" bs=1 seek=18 conv=notrunc status=none
  readelf -h "${work}/wrong-arch.so" | grep -Eq 'Machine:[[:space:]]+AArch64$'
else
  printf '\076\000' | dd of="${work}/wrong-arch.so" bs=1 seek=18 conv=notrunc status=none
  readelf -h "${work}/wrong-arch.so" | grep -Eq 'Machine:[[:space:]]+Advanced Micro Devices X86-64$'
fi

mkdir -p "${work}/wrong-abi"
chmod 0777 "${work}/wrong-abi"
# shellcheck disable=SC2016
docker run --rm --platform "${platform}" --entrypoint bash \
  --volume "${probe_source}:/workspace:ro" --volume "${work}/wrong-abi:/output" \
  "${sdk_ref}" -ceu '
    . /opt/rulego/build.env
    mkdir -p /tmp/wrong-abi/home /tmp/wrong-abi/cache
    GOENV="$GOENV" GOTOOLCHAIN="$GOTOOLCHAIN" go -C /tmp/wrong-abi work init /workspace /opt/rulego/source/server
    read -r -a flags <<<"$PLUGIN_FLAGS"
    ldflags=(); [[ -z "$PLUGIN_LDFLAGS" ]] || ldflags=(-ldflags "$PLUGIN_LDFLAGS")
    env HOME=/tmp/wrong-abi/home GOCACHE=/tmp/wrong-abi/cache GOMODCACHE=/go/pkg/mod \
      GOENV="$GOENV" GOTOOLCHAIN="$GOTOOLCHAIN" GOFLAGS="$GOFLAGS" GOEXPERIMENT="$GOEXPERIMENT" \
      GOWORK=/tmp/wrong-abi/go.work CGO_ENABLED="$CGO_ENABLED" GOOS="$GOOS" GOARCH="$GOARCH" \
      CC="$CC" CXX="$CXX" CGO_CFLAGS="$CGO_CFLAGS" CGO_CPPFLAGS="$CGO_CPPFLAGS" \
      CGO_CXXFLAGS="$CGO_CXXFLAGS" CGO_LDFLAGS="$CGO_LDFLAGS" "$TUNING_KEY=$TUNING_VALUE" \
      go -C /workspace build "-buildmode=$PLUGIN_MODE" -gcflags=all=-N "${flags[@]}" "${ldflags[@]}" -o /output/plugin.so .
  '
verify_child() {
  local variant=$1 ref=$2 host_id=${3:-} expected labels container copied
  local -a metadata_args=("${variant}" "${arch}")
  [[ -z ${host_id} ]] || metadata_args+=("${host_id}")
  retry_command 4 2 docker pull --platform "${platform}" "${ref}" >/dev/null
  labels=$(docker image inspect "${ref}" --format '{{json .Config.Labels}}')
  expected=$("${script_dir}/plugin-abi.sh" render metadata "${metadata_args[@]}")
  jq -e --argjson expected "${expected}" '. as $labels | $expected | to_entries | all(.[]; $labels[.key] == .value)' \
    <<<"${labels}" >/dev/null || die "${variant} child labels differ from the lock"
  container=$(docker create --platform "${platform}" "${ref}")
  copied=${work}/${variant}-manifest.json
  docker cp "${container}:${manifest_path}" "${copied}"
  docker rm "${container}" >/dev/null
  [[ $(jq -S -c . "${copied}") == "$("${script_dir}/plugin-abi.sh" render manifest)" ]] \
    || die "${variant} embedded ABI manifest differs from the lock"
  docker buildx imagetools inspect "${ref}" --raw | jq -er '[.layers[].size] | add'
}

sdk_compressed=$(verify_child plugin-sdk "${sdk_ref}")
sdk_uncompressed=$(docker image inspect "${sdk_ref}" --format '{{.Size}}')
runtime_evidence='{}'
while IFS=$'\t' read -r host_id host_tags; do
  runtime_context=${work}/runtime-context-${host_id}
  runtime_repository=localhost:5000/plugin-runtime-${host_id}-${arch}
  runtime_staging=''
  # The host builder writes the payload at its image-relative path, so the
  # runtime context is copied to the filesystem root and no parent directory
  # has to be synthesized during the build. It runs as the invoking identity:
  # a container writing as another UID would leave entries that this script
  # cannot restamp, and the epoch probe below would fail on every build.
  app_root=${runtime_context}/app-root/app
  abi_stage=${runtime_context}/abi-root/$(dirname -- "${manifest_path#/}")
  mkdir -p "${app_root}/data" "${abi_stage}"
  chmod 0777 "${app_root}"
  docker run --rm --platform "${platform}" --user "$(id -u):$(id -g)" \
    --entrypoint /usr/local/bin/build-plugin-host \
    --env RULEGO_EDITOR_SOURCE=/input/editor --env "RULEGO_HOST_ID=${host_id}" \
    --env "HOST_TAGS=${host_tags}" \
    --env RULEGO_OUTPUT_ROOT=/out/rootfs \
    --volume "${context}/runtime/editor:/input/editor:ro" \
    --volume "${app_root}:/out/rootfs" "${sdk_ref}"
  cp -- "${context}/manifest/plugin-abi.json" "${abi_stage}/$(basename -- "${manifest_path}")"
  [[ -d ${app_root}/data ]] || die "${host_id} runtime rootfs has no data directory"
  stamp_reproducible_tree "${runtime_context}" "${reproducible_epoch}"
  assert_reproducible_tree "${runtime_context}" "${reproducible_epoch}"

  label_args plugin-runtime "${host_id}"
  env SOURCE_DATE_EPOCH="${reproducible_epoch}" \
    docker buildx build --file "${repository_root}/Dockerfile.plugin-runtime" --platform "${platform}" \
    --build-arg "RUNTIME_BASE=${runtime_base}" \
    "${IMAGE_LABELS[@]}" --provenance=mode=max --sbom=true \
    --metadata-file "${work}/runtime-build-${host_id}.json" \
    --output "type=registry,name=${runtime_repository}:candidate" "${runtime_context}"
  inspect_native "${runtime_repository}:candidate" "${work}/runtime-index-${host_id}.json"
  runtime_index=$(jq -er '.digest' "${work}/runtime-index-${host_id}.json")
  runtime_child=$(jq -er --arg arch "${arch}" \
    '.manifests[] | select(.platform.os=="linux" and .platform.architecture==$arch) | .digest' \
    "${work}/runtime-index-${host_id}.json")
  runtime_ref=${runtime_repository}@${runtime_child}

  # Same claim for the host image: the host rootfs is produced by the SDK
  # builder container, so a payload that depends on when it ran would otherwise
  # reach publication carrying the clock.
  runtime_recheck=$(reproduce_recheck "${runtime_repository}" plugin-runtime "${host_id}" \
    "${repository_root}/Dockerfile.plugin-runtime" "${runtime_context}" \
    --build-arg "RUNTIME_BASE=${runtime_base}")
  [[ ${runtime_recheck} == "${runtime_child}" ]] ||
    die "${arch} ${host_id} runtime child digest is not reproducible: ${runtime_child} then ${runtime_recheck}"
  log "${arch} ${host_id} runtime child digest reproduced: ${runtime_child}"

  "${script_dir}/verify-plugin-runtime.sh" filesystem "${runtime_ref}" "${arch}" >"${work}/runtime-uncompressed-${host_id}.txt"
  expected_version=''
  if jq -e '.build.host_ldflags | length > 0' <<<"${build_json}" >/dev/null; then
    expected_version=$(jq -er '.rulego_server.release_version | ltrimstr("v")' <<<"${build_json}")
  fi
  PLUGIN_ABI_SERVER_VERSION="${expected_version}" \
    "${script_dir}/verify-plugin-runtime.sh" load "${runtime_ref}" "${arch}" "${work}/sdk-output/sdk-probe-${arch}.so"
  if [[ ${legacy_expectation} == load ]]; then
    "${script_dir}/verify-plugin-runtime.sh" load "${runtime_ref}" "${arch}" "${work}/sdk-output/legacy-sdk-probe-${arch}.so"
    legacy_runtime_result='{"status":"passed","operation":"load-invoke-restart"}'
  elif [[ ${legacy_expectation} == reject ]]; then
    PLUGIN_ABI_REJECTION_KIND=go-package \
      "${script_dir}/verify-plugin-runtime.sh" reject "${runtime_ref}" "${arch}" "${work}/sdk-output/legacy-sdk-probe-${arch}.so"
    legacy_runtime_result='{"status":"rejected","operation":"reject","reason":"go-package"}'
    log "previous-sdk-check arch=${arch} host=${host_id} image=${runtime_ref} status=rejected reason=go-package previous_go=${legacy_go} candidate_go=${candidate_go}"
  else
    legacy_runtime_result='{"status":"not-run","reason":"declared-toolchain-incompatibility"}'
    log "previous-sdk-check arch=${arch} host=${host_id} image=${runtime_ref} status=not-run reason=declared-toolchain-incompatibility previous_go=${legacy_go} candidate_go=${candidate_go}"
  fi
  component_expectation=absent
  if [[ ",${host_tags}," == *",with_ai,"* || ",${host_tags}," == *",with_all,"* ]]; then
    component_expectation=present
  fi
  "${script_dir}/verify-plugin-runtime.sh" component "${runtime_ref}" "${arch}" \
    "${component_expectation}" ai/agent
  "${script_dir}/verify-plugin-runtime.sh" reject "${runtime_ref}" "${arch}" "${work}/wrong-arch.so"
  "${script_dir}/verify-plugin-runtime.sh" reject "${runtime_ref}" "${arch}" "${work}/wrong-abi/plugin.so"
  "${script_dir}/verify-plugin-runtime.sh" missing-libc "${runtime_ref}" "${arch}"

  runtime_compressed=$(verify_child plugin-runtime "${runtime_ref}" "${host_id}")
  runtime_uncompressed=$(docker image inspect "${runtime_ref}" --format '{{.Size}}')
  if [[ $(jq -er '.release_state' <<<"${ci_json}") == ready ]]; then
    limits=$("${script_dir}/plugin-abi.sh" render size-limit "${arch}" "${host_id}")
    ((runtime_compressed <= $(jq -er '.runtime.compressed' <<<"${limits}"))) ||
      die "${arch} ${host_id} runtime compressed image exceeds its ceiling"
    ((runtime_uncompressed <= $(jq -er '.runtime.uncompressed' <<<"${limits}"))) ||
      die "${arch} ${host_id} runtime uncompressed image exceeds its ceiling"
  fi

  if [[ ${stage} == true ]]; then
    runtime_staging="ghcr.io/${owner}/${runtime_image}:staging-${packaging_revision}-${arch}-${host_id}"
    retry_command 4 2 docker buildx imagetools create --tag "${runtime_staging}" \
      "${runtime_repository}@${runtime_index}"
    inspect_native "${runtime_staging}" "${work}/runtime-staging-${host_id}.json"
    [[ $(jq -er '.digest' "${work}/runtime-staging-${host_id}.json") == "${runtime_index}" ]]
  fi

  runtime_evidence=$(jq -c --arg host_id "${host_id}" --arg local "${runtime_repository}" \
    --arg staging "${runtime_staging}" --arg index "${runtime_index}" --arg child "${runtime_child}" \
    --argjson previous_sdk_check "${legacy_runtime_result}" \
    --argjson compressed "${runtime_compressed}" --argjson uncompressed "${runtime_uncompressed}" \
    '.[$host_id] = {
      local_repository:$local,
      staging_reference:($staging | if length == 0 then null else . end),
      index_digest:$index,
      child_digest:$child,
      previous_sdk_check:$previous_sdk_check,
      compressed_size:$compressed,
      uncompressed_size:$uncompressed
    }' <<<"${runtime_evidence}")
done < <(jq -r '.hosts[] | [.id, (.tags | join(","))] | @tsv' <<<"${ci_json}")

if [[ $(jq -er '.release_state' <<<"${ci_json}") == ready ]]; then
  limits=$("${script_dir}/plugin-abi.sh" render size-limit "${arch}" plugin)
  sdk_compressed_limit=$(jq -er '.sdk.compressed' <<<"${limits}")
  sdk_uncompressed_limit=$(jq -er '.sdk.uncompressed' <<<"${limits}")
  ((sdk_compressed <= sdk_compressed_limit)) ||
    die "${arch} SDK compressed image exceeds its ceiling: actual=${sdk_compressed} limit=${sdk_compressed_limit} bytes"
  ((sdk_uncompressed <= sdk_uncompressed_limit)) ||
    die "${arch} SDK uncompressed image exceeds its ceiling: actual=${sdk_uncompressed} limit=${sdk_uncompressed_limit} bytes"
fi

if [[ ${stage} == true ]]; then
  retry_command 4 2 docker buildx imagetools create --tag "${sdk_staging}" \
    "${sdk_repository}@${sdk_index}"
  inspect_native "${sdk_staging}" "${work}/sdk-staging.json"
  [[ $(jq -er '.digest' "${work}/sdk-staging.json") == "${sdk_index}" ]]
fi

jq -S -n \
  --arg architecture "${arch}" --arg platform "${platform}" --arg abi_id "${abi_id}" \
  --arg lock_digest "${lock_digest}" --arg packaging_revision "${packaging_revision}" \
  --arg abi_manifest_digest "${abi_manifest_digest}" \
  --arg legacy_abi_id "${legacy_abi_id}" --arg legacy_sdk_index "${legacy_sdk_index}" \
  --arg legacy_sdk_child "${legacy_sdk_child}" --arg legacy_sdk_reference "${legacy_sdk_ref}" \
  --argjson previous_runtime "$(jq '.runtime' <<<"${compatibility_json}")" \
  --arg expectation "${legacy_expectation}" \
  --arg previous_go "${legacy_go}" --arg candidate_go "${candidate_go}" \
  --arg probe_sha256 "$(sha256_file "${work}/sdk-output/legacy-sdk-probe-${arch}.so")" \
  --arg sdk_local "${sdk_repository}" --arg sdk_staging "${sdk_staging}" \
  --arg sdk_index "${sdk_index}" --arg sdk_child "${sdk_child}" \
  --argjson sdk_compressed "${sdk_compressed}" --argjson sdk_uncompressed "${sdk_uncompressed}" \
  --argjson runtime "${runtime_evidence}" '
  {architecture:$architecture,platform:$platform,abi_id:$abi_id,lock_digest:$lock_digest,
   abi_manifest_digest:$abi_manifest_digest,
   packaging_revision:$packaging_revision,
   compatibility_probe:{abi_id:$legacy_abi_id,sdk_index_digest:$legacy_sdk_index,
     sdk_child_digest:$legacy_sdk_child,sdk_reference:$legacy_sdk_reference,
     previous_runtime:$previous_runtime, previous_runtime_load:"passed",
     previous_go_version:$previous_go, candidate_go_version:$candidate_go,
     candidate_expectation:$expectation, probe_sha256:$probe_sha256},
   sdk:{local_repository:$sdk_local,staging_reference:($sdk_staging | if length == 0 then null else . end),index_digest:$sdk_index,
        child_digest:$sdk_child,compressed_size:$sdk_compressed,uncompressed_size:$sdk_uncompressed},
   runtime:$runtime}
  ' >"${repository_root}/tmp/plugin-abi-${arch}.json"

log "verified Plugin ABI SDK/runtime for ${platform}; evidence: tmp/plugin-abi-${arch}.json"
