#!/usr/bin/env bash
# shellcheck disable=SC2016

set -Eeuo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "${script_dir}/.."
# shellcheck source=scripts/rulego-module-identity.sh
source scripts/rulego-module-identity.sh
test_tmp_root=${TMP_ROOT:-${PWD}/tmp}
if [[ ${test_tmp_root} =~ ^[A-Za-z]: ]]; then test_tmp_root=$(cygpath -u "${test_tmp_root}"); fi
mkdir -p "${test_tmp_root}"
test_tmp_root=$(cd -- "${test_tmp_root}" && pwd)
work=$(mktemp -d "${test_tmp_root}/module-identity.XXXXXX")
cleanup() {
  local resolved_work
  resolved_work=$(cd -- "${work}" && pwd) || return 1
  [[ ${resolved_work} == "${test_tmp_root}/module-identity."* &&
     $(dirname -- "${resolved_work}") == "${test_tmp_root}" ]] || return 1
  rm -rf -- "${resolved_work}"
}
trap cleanup EXIT

expect_failure() {
  if "$@" >"${work}/stdout" 2>"${work}/stderr"; then
    printf 'expected identity failure: %s\n' "$*" >&2; exit 1
  fi
}

CORE_MODULE=github.com/rulego/rulego
CORE_VERSION=v1.0.1
CORE_SOURCE_MODULE=github.com/example/rulego
CORE_SOURCE_VERSION=v0.0.0-20260101120000-aaaaaaaaaaaa
CORE_SOURCE_SUM=h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
gomod_sum=h1:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=
source_revision=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
jq -n --arg module "${CORE_SOURCE_MODULE}" --arg version "${CORE_SOURCE_VERSION}" \
  --arg sum "${CORE_SOURCE_SUM}" --arg gomod "${gomod_sum}" --arg revision "${source_revision}" '
  {rulego_core:{module:"github.com/rulego/rulego",version:"v1.0.1",revision:("b"*40)},
   module_graph:{replacements:[{module:"github.com/rulego/rulego",
     source:{module:$module,version:$version,repository:("https://"+$module),
             revision:$revision,sum:$sum,goModSum:$gomod}}]}}
  ' >"${work}/config.json"
config=$(cat "${work}/config.json")
rulego_validate_core_source "${work}/config.json"
jq '.module_graph.replacements=[]' "${work}/config.json" >"${work}/canonical.json"
rulego_validate_core_source "${work}/canonical.json"
# Source selection admits stable tags and x/mod's five pseudo-version forms.
for version in \
  v1.2.3 \
  v1.0.2-0.20260101120000-aaaaaaaaaaaa \
  v1.0.2-0.20260101120000-aaaaaaaaaaaa+incompatible \
  v1.1.0-rc.1.0.20260101120000-aaaaaaaaaaaa \
  v1.1.0-rc.1.0.20260101120000-aaaaaaaaaaaa+incompatible; do
  jq --arg version "${version}" '.module_graph.replacements[0].source.version=$version' \
    "${work}/config.json" >"${work}/version.json"
  rulego_validate_core_source "${work}/version.json"
done
for version in \
  v1.0.2-0-20260101120000-aaaaaaaaaaaa \
  v1.0.2-20260101120000-aaaaaaaaaaaa \
  v1.0.0-20260101120000-aaaaaaaaaaaa+incompatible \
  v1.1.0-01.0.20260101120000-aaaaaaaaaaaa \
  v1.1.0-rc..1.0.20260101120000-aaaaaaaaaaaa \
  v1.01.2-0.20260101120000-aaaaaaaaaaaa \
  v1.0.2-0.20260101120000-cccccccccccc+incompatible; do
  jq --arg version "${version}" '.module_graph.replacements[0].source.version=$version' \
    "${work}/config.json" >"${work}/version.json"
  expect_failure rulego_validate_core_source "${work}/version.json"
done
for mutation in \
  'del(.module_graph.replacements[0].source.sum)' \
  '.module_graph.replacements[0].extra=true' \
  '.module_graph.replacements[0].source.extra=true' \
  '.module_graph.replacements[0].module="example.com/other"' \
  '.module_graph.replacements[0].source.module="../rulego"' \
  '.module_graph.replacements[0].source.module="github.com/../rulego"' \
  '.module_graph.replacements[0].source.version=""' \
  '.module_graph.replacements[0].source.version="v0.0.0-20260101120000-cccccccccccc"' \
  '.module_graph.replacements[0].source.repository="https://github.com/other/rulego"' \
  '.module_graph.replacements[0].source.revision="aaaaaaaaaaaa"' \
  '.module_graph.replacements[0].source.sum="h1:partial"' \
  '.module_graph.replacements[0].source.sum="h1:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="' \
  '.module_graph.replacements[0].source.sum += "\n"' \
  '.module_graph.replacements += .module_graph.replacements' \
  '.module_graph.replacements=null'; do
  jq "${mutation}" "${work}/config.json" >"${work}/bad.json"
  expect_failure rulego_validate_core_source "${work}/bad.json"
done

jq -n --argjson config "${config}" '
  [{Path:"github.com/rulego/rulego/server",Main:true},
   {Path:$config.rulego_core.module,Version:$config.rulego_core.version,
    Replace:($config.module_graph.replacements[0].source |
      {Path:.module,Version:.version,Sum:.sum,GoModSum:.goModSum})}][]
  ' >"${work}/selected.json"
rulego_verify_selected_core "${config}" "${work}/selected.json"
jq -s '.[1] | del(.Replace)' "${work}/selected.json" >"${work}/canonical-selected.json"
rulego_verify_selected_core "$(cat "${work}/canonical.json")" "${work}/canonical-selected.json"
expect_failure rulego_verify_selected_core "$(cat "${work}/canonical.json")" "${work}/selected.json"
for mutation in \
  '(.[1].Replace.Path)="../local"' \
  '(.[1].Replace.Version)="v0.0.0-20260101120000-cccccccccccc"' \
  '(.[1].Replace.Sum)="h1:wrong"' \
  'del(.[1].Replace.GoModSum)' \
  '(.[1].Version)="v1.0.2"' \
  '(.[1].Main)=true' \
  '. += [.[1]]' \
  '. += [{Path:"example.com/extra",Replace:{Path:"example.com/other",Version:"v1.0.0"}}]'; do
  jq -s "${mutation} | .[]" "${work}/selected.json" >"${work}/bad.json"
  expect_failure rulego_verify_selected_core "${config}" "${work}/bad.json"
done

jq -n --argjson config "${config}" '
  {Replace:[{Old:{Path:$config.rulego_core.module},
   New:($config.module_graph.replacements[0].source|{Path:.module,Version:.version})}]}
  ' >"${work}/manifest.json"
rulego_verify_core_manifest "${config}" "${work}/manifest.json"
for mutation in \
  '.Replace[0].Old.Path="example.com/other"' \
  '.Replace[0].New.Path="../local"' \
  '.Replace[0].Old.Version="v1.0.2"' \
  '.Replace += .Replace'; do
  jq "${mutation}" "${work}/manifest.json" >"${work}/bad.json"
  expect_failure rulego_verify_core_manifest "${config}" "${work}/bad.json"
done

printf 'module %s\n\ngo 1.20\n' "${CORE_MODULE}" >"${work}/source.go.mod"
jq -n --argjson config "${config}" --arg gomod "${work}/source.go.mod" '
  $config.module_graph.replacements[0].source |
  {Path:.module,Version:.version,Sum:.sum,GoModSum:.goModSum,GoMod:$gomod,
   Origin:{VCS:"git",URL:.repository,Hash:.revision}}
  ' >"${work}/download.json"
rulego_verify_source_download "${config}" "${work}/download.json"
for mutation in \
  '.Path="github.com/other/rulego"' \
  '.Version="v1.0.0"' \
  '.Sum="h1:wrong"' \
  '.GoModSum="h1:wrong"' \
  '.Origin.VCS="hg"' \
  '.Origin.URL="https://github.com/other/rulego"' \
  '.Origin.Hash="aaaaaaaaaaaa"' \
  'del(.Origin)' \
  '.Error="unavailable"' \
  '.Replace={Path:"../local"}'; do
  jq "${mutation}" "${work}/download.json" >"${work}/bad.json"
  expect_failure rulego_verify_source_download "${config}" "${work}/bad.json"
done
printf 'module github.com/other/rulego\n' >"${work}/source.go.mod"
expect_failure rulego_verify_source_download "${config}" "${work}/download.json"

printf '\tdep\t%s\t%s\n\t=>\t%s\t%s\t%s\n' \
  "${CORE_MODULE}" "${CORE_VERSION}" "${CORE_SOURCE_MODULE}" "${CORE_SOURCE_VERSION}" "${CORE_SOURCE_SUM}" \
  >"${work}/binary.txt"
rulego_verify_binary_core "${work}/binary.txt"
cp "${work}/binary.txt" "${work}/valid-binary.txt"
# A correct fork tuple under an unrelated dependency must not satisfy the core.
printf '\tdep\t%s\t%s\n\tdep\texample.com/unrelated\tv1.0.0\n\t=>\t%s\t%s\t%s\n' \
  "${CORE_MODULE}" "${CORE_VERSION}" "${CORE_SOURCE_MODULE}" "${CORE_SOURCE_VERSION}" "${CORE_SOURCE_SUM}" \
  >"${work}/binary.txt"
expect_failure rulego_verify_binary_core "${work}/binary.txt"
for substitution in 's/v1.0.1/v1.0.10/' 's/aaaaaaaaaaaa/cccccccccccc/' 's/h1:AAA/h1:CCC/'; do
  sed "${substitution}" "${work}/valid-binary.txt" >"${work}/binary.txt"
  expect_failure rulego_verify_binary_core "${work}/binary.txt"
done
cat "${work}/valid-binary.txt" "${work}/valid-binary.txt" >"${work}/binary.txt"
expect_failure rulego_verify_binary_core "${work}/binary.txt"
CORE_SOURCE_MODULE='' CORE_SOURCE_VERSION='' CORE_SOURCE_SUM=''
expect_failure rulego_verify_binary_core "${work}/valid-binary.txt"
printf '\tdep\t%s\t%s\th1:canonical\n' "${CORE_MODULE}" "${CORE_VERSION}" >"${work}/binary.txt"
rulego_verify_binary_core "${work}/binary.txt"
printf 'Closed RuleGo source, selected graph, manifest, download and associated binary identity checks passed\n'
