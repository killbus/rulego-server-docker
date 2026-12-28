#!/usr/bin/env bash

set -Eeuo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/lib.sh
source "${script_dir}/lib.sh"
[[ ${GITHUB_ACTIONS:-} == true ]] || die 'graph discovery runs only in GitHub Actions'
[[ $# == 1 ]] || die 'usage: scripts/discover-plugin-abi.sh <amd64|arm64>'
build_json=$("${script_dir}/plugin-abi.sh" render build "$1")
export PLUGIN_ABI_GO_IMAGE
PLUGIN_ABI_GO_IMAGE=$(jq -er '.native.sdk_base' <<<"${build_json}")
"${script_dir}/prepare-plugin-abi.sh" "$1" --discover "${script_dir}/../tmp/plugin-abi-discovery-$1"
