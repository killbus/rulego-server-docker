#!/usr/bin/env bash

set -Eeuo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/lib.sh
source "${script_dir}/lib.sh"

[[ $# == 4 ]] || die 'usage: prepare-compatibility-probe.sh <SDK@digest> <arch> <abi-id> <output>'
sdk=$1 arch=$2 abi=$3 output=$4
[[ ${sdk} =~ @sha256:[0-9a-f]{64}$ ]] || die 'compatibility SDK must be digest-pinned'
[[ ${arch} == amd64 || ${arch} == arm64 ]] || die 'unsupported compatibility architecture'
[[ ! -e ${output} ]] || die 'compatibility probe output already exists'
require_command docker jq sha256sum
mkdir -p "${output}/source"
container=$(docker create --platform "linux/${arch}" "${sdk}")
trap 'docker rm "${container}" >/dev/null 2>&1 || true' EXIT
docker cp "${container}:/abi-manifest.json" "${output}/manifest.json"
docker cp "${container}:/opt/rulego/source/server/go.mod" "${output}/server.go.mod"
docker cp "${container}:/opt/rulego/source/server/go.sum" "${output}/source/go.sum"
docker cp "${container}:/opt/rulego/source/testdata/plugin/plugin.go" "${output}/source/plugin.go"
jq -e --arg abi "${abi}" --arg arch "${arch}" '
  .abi_id == $abi and .abi.go.goos == "linux" and
  (.abi.go.targets | any(.goarch == $arch))
' "${output}/manifest.json" >/dev/null || die 'compatibility SDK manifest identity mismatch'
[[ $(sha256_file "${output}/server.go.mod") == $(jq -er '.abi.rulego_server.go_mod_sha256' "${output}/manifest.json") ]] ||
  die 'compatibility SDK source go.mod mismatch'
[[ $(sha256_file "${output}/source/go.sum") == $(jq -er '.abi.rulego_server.go_sum_sha256' "${output}/manifest.json") ]] ||
  die 'compatibility SDK source go.sum mismatch'
# The old source, Go directive, core requirement and checksums are one input set.
# None is borrowed from the candidate; in particular Go cannot auto-upgrade the
# old probe to the new compiler to make a compatibility check accidentally pass.
printf 'module example.com/rulego-abi-probe\n\ngo %s\n\nrequire %s %s\n' \
  "$(jq -er '.abi.go.version' "${output}/manifest.json")" \
  "$(jq -er '.abi.rulego_core.module' "${output}/manifest.json")" \
  "$(jq -er '.abi.rulego_core.version' "${output}/manifest.json")" >"${output}/source/go.mod"
