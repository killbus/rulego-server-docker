#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2031

set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd -- "${script_dir}/.." && pwd)
cd "${repository_root}"

# shellcheck source=tests/helpers.sh
source "${script_dir}/helpers.sh"
test_tmp_base=$(fixture_tmp_root)
test_root=$(mktemp -d "${test_tmp_base}/prepare-plugin-abi.XXXXXX")
trap 'cleanup_fixture "${test_tmp_base}" "${test_root}" prepare-plugin-abi' EXIT
mkdir -p "${test_root}/bin" "${test_root}/source/server" "${test_root}/build" "${test_root}/editor"
printf '<html>locked editor</html>\n' >"${test_root}/editor/index.html"

go_version=$(jq -er '.abi.go.version' plugin-abi.lock)
printf '%s\n' "${go_version}" >"${test_root}/go-version"
printf 'module github.com/rulego/rulego/server\n\ngo %s\n' "${go_version}" >"${test_root}/source/server/go.mod"
: >"${test_root}/source/server/go.sum"
printf 'config\n' >"${test_root}/source/server/config.conf"
printf '{}\n' >"${test_root}/source/server/node_pool.json"
# The build driver copies the probe plugin out of the source tree, so the fake
# source has to carry it for the context-path check below to mean anything.
mkdir -p "${test_root}/source/testdata/plugin"
printf 'package plugin\n' >"${test_root}/source/testdata/plugin/plugin.go"

core_version=$(jq -r '.abi.rulego_core.version' plugin-abi.lock)
revision=$(jq -r '.abi.rulego_server.revision' plugin-abi.lock)
printf 'github.com/rulego/rulego %s\ngithub.com/rulego/rulego/server\n' "${core_version}" >"${test_root}/module-list.txt"
printf 'github.com/rulego/rulego/server github.com/rulego/rulego@%s\n' "${core_version}" >"${test_root}/module-graph.txt"
printf '%s\n' "${core_version}" >"${test_root}/core-version"

jq \
  --arg mod "$(sha256sum "${test_root}/source/server/go.mod" | awk '{print $1}')" \
  --arg sum "$(sha256sum "${test_root}/source/server/go.sum" | awk '{print $1}')" \
  --arg list "$(sha256sum "${test_root}/module-list.txt" | awk '{print $1}')" \
  --arg graph "$(sha256sum "${test_root}/module-graph.txt" | awk '{print $1}')" '
    .abi.rulego_server.go_mod_sha256 = $mod |
    .abi.rulego_server.go_sum_sha256 = $sum |
    # This first fake resolver is canonical; fork mode is exercised below.
    .abi.module_graph.replacements = [] |
    .abi.module_graph.list_sha256 = $list |
    .abi.module_graph.graph_sha256 = $graph
  ' plugin-abi.lock >"${test_root}/lock-with-stale-id.json"
# Match scripts/plugin-abi.sh canonicalization: the Windows jq build appends a
# carriage return per output line, which would make this fixture derive a
# different abi_id than the validator expects. No-op on the CI (LF) emitter.
new_id="abi-$(jq -S -c '.abi' "${test_root}/lock-with-stale-id.json" | tr -d '\r' | sha256sum | awk '{print $1}')"
jq --arg id "${new_id}" '.abi_id = $id' "${test_root}/lock-with-stale-id.json" >"${test_root}/lock.json"

cat >"${test_root}/bin/git" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ $1 == init ]]; then
  mkdir -p "${@: -1}"
  exit 0
fi
[[ $1 == -C ]]
checkout=$2
shift 2
case $1 in
  remote|checkout|status) exit 0 ;;
  fetch) cp -a "${FAKE_RULEGO_SOURCE}/." "${checkout}/" ;;
  rev-parse)
    if [[ ${2:-} == refs/tags/* ]]; then
      printf '%s\n' "${FAKE_RULEGO_RELEASE_REVISION:-${FAKE_RULEGO_REVISION}}"
    else
      printf '%s\n' "${FAKE_RULEGO_REVISION}"
    fi
    ;;
  *) exit 2 ;;
esac
EOF

cat >"${test_root}/bin/go" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
fake_root=$(cd -- "$(dirname -- "$0")/.." && pwd)
core_version=$(cat "${fake_root}/core-version")
case "$*" in
  'mod download all'|'list -m all'|'mod graph'|'list -m -json all'|list\ -m\ -f*' all')
    printf '%s\n' "$PWD" >>"${fake_root}/module-command-paths"
    ;;
esac
case "$*" in
  'env GOVERSION') printf 'go%s\n' "$(cat "${fake_root}/go-version")" ;;
  'mod download all')
    printf 'resolver-only mutation\n' >>go.sum
    printf '%s\n' "$PWD" >"${fake_root}/resolver-path"
    cp -- go.sum "${fake_root}/resolver-go.sum-after-download"
    # A real download leaves transparency-log tiles in the module cache, and
    # which tiles exist depends on how long the log is that day. The stub has
    # to reproduce that stimulus, or the pruning at the stamp boundary could
    # pass by never having been given anything to prune.
    mkdir -p "${GOMODCACHE:?}/cache/download/sumdb/sum.golang.org/tile/8/0/x275"
    printf 'tile\n' >"${GOMODCACHE:?}/cache/download/sumdb/sum.golang.org/tile/8/0/x275/090"
    printf '%s\n' "${GOMODCACHE:?}/cache/download/sumdb" >"${fake_root}/sumdb-witness-path"
    ;;
  'list -m all') cat "${fake_root}/module-list.txt" ;;
  'mod graph') cat "${fake_root}/module-graph.txt" ;;
  'list -m -json all')
    if [[ -f ${fake_root}/fork-selected.json ]]; then cat "${fake_root}/fork-selected.json"; exit; fi
    printf '{"Path":"github.com/rulego/rulego/server","Main":true}\n'
    printf '{"Path":"github.com/rulego/rulego","Version":"%s"}\n' "${core_version}"
    ;;
  list\ -m\ -f*' all')
    printf '%s\n' "$*" >"${fake_root}/module-identity-invocation"
    if [[ -f ${fake_root}/fork-modules.tsv ]]; then
      cat "${fake_root}/fork-modules.tsv"
    else
      printf 'github.com/rulego/rulego\t%s\tfalse\t\t\th1:module\th1:gomod\n' "${core_version}"
      printf 'github.com/rulego/rulego/server\t\ttrue\t\t\t\t\n'
    fi
    # Any command that resolves modules can re-open the transparency log, so
    # the last one must be able to re-create the witness. Without this the
    # ordering guard for the pruning boundary would only detect a moved line
    # and never the pathology it exists to prevent.
    mkdir -p "${GOMODCACHE:?}/cache/download/sumdb/sum.golang.org/tile/8/1/x001"
    printf 'tile\n' >"${GOMODCACHE:?}/cache/download/sumdb/sum.golang.org/tile/8/1/x001/074"
    printf 'late\n' >>"${fake_root}/sumdb-reopened"
    ;;
  'mod edit -json') cat "${fake_root}/fork-manifest.json" ;;
  'mod download -json '*)
    printf '%s\n' "$*" >"${fake_root}/source-download-invocation"
    cat "${fake_root}/fork-download.json"
    ;;
  *) printf 'unexpected fake go invocation: %s\n' "$*" >&2; exit 2 ;;
esac
EOF
chmod +x "${test_root}/bin/git" "${test_root}/bin/go"
cat >"${test_root}/bin/fetch-editor" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
mkdir -p "$1"
cp -a -- "${FAKE_EDITOR_SOURCE}/." "$1/"
EOF
chmod +x "${test_root}/bin/fetch-editor"

run_prepare() {
  env \
    PATH="${test_root}/bin:${PATH}" \
    PLUGIN_ABI_LOCK="${RUN_LOCK:-${test_root}/lock.json}" \
    PLUGIN_ABI_BUILD_ROOT="${RUN_BUILD_ROOT:-${test_root}/build}" \
    PLUGIN_ABI_TMP_ROOT="${test_root}" \
    PLUGIN_ABI_EDITOR_FETCHER="${test_root}/bin/fetch-editor" \
    FAKE_EDITOR_SOURCE="${test_root}/editor" \
    FAKE_RULEGO_SOURCE="${test_root}/source" \
    FAKE_RULEGO_REVISION="${RUN_REVISION:-${revision}}" \
    FAKE_RULEGO_RELEASE_REVISION="${RUN_RELEASE_REVISION:-${revision}}" \
    scripts/prepare-plugin-abi.sh amd64 "$@"
}

run_prepare >/dev/null
output=${test_root}/build/plugin-abi
[[ -f ${output}/stage-root/opt/rulego/source/server/go.mod ]]
[[ -f ${test_root}/resolver-go.sum-after-download ]]
grep -Fqx 'resolver-only mutation' "${test_root}/resolver-go.sum-after-download"
resolver_path=$(<"${test_root}/resolver-path")
[[ ${resolver_path} == ${test_root}/plugin-abi-prepare.*/resolver ]]
[[ $(wc -l <"${test_root}/module-command-paths") == 5 ]]
if grep -Fvxq -- "${resolver_path}" "${test_root}/module-command-paths"; then
  exit 1
fi
cmp -s "${test_root}/source/server/go.mod" "${output}/stage-root/opt/rulego/source/server/go.mod"
cmp -s "${test_root}/source/server/go.sum" "${output}/stage-root/opt/rulego/source/server/go.sum"
[[ $(sha256sum "${output}/stage-root/opt/rulego/source/server/go.mod" | awk '{print $1}') == \
  $(jq -r '.abi.rulego_server.go_mod_sha256' "${test_root}/lock.json") ]]
[[ $(sha256sum "${output}/stage-root/opt/rulego/source/server/go.sum" | awk '{print $1}') == \
  $(jq -r '.abi.rulego_server.go_sum_sha256' "${test_root}/lock.json") ]]
[[ -f ${output}/manifest/plugin-abi.json ]]
[[ -f ${output}/manifest/module-list.txt ]]
[[ -f ${output}/manifest/host-modules.tsv ]]
[[ -f ${output}/runtime/editor/index.html ]]
[[ -x ${output}/stage-root/usr/local/bin/rulego-plugin-build ]]
[[ -x ${output}/stage-root/usr/local/bin/build-plugin-host ]]
[[ -f ${output}/stage-root/usr/local/bin/rulego-module-identity.sh ]]
[[ -f ${output}/stage-root/abi-manifest.json ]]
[[ -f ${output}/stage-root/usr/share/rulego/plugin-abi.json ]]
cmp -s "${output}/stage-root/abi-manifest.json" "${output}/stage-root/usr/share/rulego/plugin-abi.json"
cmp -s "${output}/manifest/plugin-abi.json" "${output}/stage-root/usr/share/rulego/plugin-abi.json"
# The staged roots are the reproducibility boundary: every entry, including the
# directories that git checkout and the editor fetcher create, must carry the
# locked epoch and canonical modes rather than the state of whoever ran the
# preparation. assert_staged is the shipped probe, not a copy of its logic.
epoch=$(jq -r '.distribution.recipe.reproducible_epoch' "${test_root}/lock.json")
assert_staged() {
  local root=$1
  (
    # shellcheck source=scripts/lib.sh
    source scripts/lib.sh
    assert_reproducible_tree "${root}" "${epoch}"
  )
}
for staged in "${output}/stage-root" "${output}/gomodcache-root"; do
  assert_staged "${staged}"
done
[[ -d ${output}/gomodcache-root/go/pkg/mod ]]

# The fetch stub always leaves a transparency-log tile in the module cache it
# is handed, so the pruning at the stamp boundary is exercised rather than
# skipped. Proving the witness arrived is the first half: without it the gate
# would pass on a run where nothing ever needed pruning, the same class of
# vacuous green as a check that never met the pathology it exists to stop. The
# witness path is recorded while the context still sits in its stage directory,
# because pruning happens before the atomic move into the build root.
witness_path=$(<"${test_root}/sumdb-witness-path")
if [[ ${witness_path} != "${test_root}"/* ]] ||
  [[ ${witness_path} != */gomodcache-root/go/pkg/mod/cache/download/sumdb ]]; then
  printf 'the fetch stub did not write its witness into the staged module cache: %s\n' "${witness_path}" >&2
  exit 1
fi
if [[ -e ${output}/gomodcache-root/go/pkg/mod/cache/download/sumdb ]]; then
  printf 'the staged module cache still carries transparency-log witnesses\n' >&2
  exit 1
fi
# The reopen marker proves the witness was re-created by a command after the
# download, so the tree that reached the pruning boundary was not empty and the
# pruner was never handed a directory that no longer existed.
if [[ ! -s ${test_root}/sumdb-reopened ]]; then
  printf 'the fetch stub never re-opened the transparency log after the download\n' >&2
  exit 1
fi

# The build driver only runs inside GitHub Actions, so nothing else proves that
# the context paths it reads exist. Resolving them here turns a layout rename in
# one script into a local failure instead of a native job that dies on cp.
driver=scripts/plugin-abi-build.sh
while IFS= read -r context_path; do
  [[ -e ${output}/${context_path} ]] || {
    printf 'build driver reads a context path that preparation does not produce: %s\n' \
      "${context_path}" >&2
    exit 1
  }
done < <(
  grep -o '\${context}/[A-Za-z0-9._/-]*' "${driver}" |
    sed 's|^\${context}/||' | LC_ALL=C sort -u
)
grep -Fxq "GOARCH=amd64" "${output}/manifest/build.env"
grep -Eq '^ABI_ID=abi-[0-9a-f]{64}$' "${output}/manifest/build.env"
if grep -Eq '^(HOST_ID|HOST_TAGS|HOST_VARIANTS|SERVER_REVISION|PLUGIN_WORKSPACE)=' \
  "${output}/manifest/build.env"; then
  die 'the SDK environment still exports a host or packaging variable'
fi
# Hosts are distribution, not ABI: the manifest the image carries names only the ABI
# closure and its identity, so a host edit cannot move the published bytes' identity.
jq -e --arg abi "$(jq -r '.abi_id' "${test_root}/lock.json")" '
  .abi_id == $abi and (has("distribution") | not) and
  (.abi.build | has("hosts") | not)' "${output}/manifest/plugin-abi.json" >/dev/null
cmp -s "${test_root}/module-list.txt" "${output}/manifest/module-list.txt"
grep -Fqx $'github.com/rulego/rulego\t'"${core_version}"$'\tfalse\t\t\th1:module\th1:gomod' \
  "${output}/manifest/host-modules.tsv"

printf 'preserve\n' >"${output}/sentinel"
expect_atomic_failure() {
  local description=$1
  shift
  if "$@" >"${test_root}/stdout" 2>"${test_root}/stderr"; then
    printf 'expected preparation failure: %s\n' "${description}" >&2
    exit 1
  fi
  [[ $(cat "${output}/sentinel") == preserve ]]
}

run_bad_revision() { RUN_REVISION=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa run_prepare; }
expect_atomic_failure 'revision mismatch' run_bad_revision

run_bad_release() { RUN_RELEASE_REVISION=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa run_prepare; }
expect_atomic_failure 'release/source mismatch' run_bad_release

cp "${test_root}/source/server/go.mod" "${test_root}/go.mod.good"
printf '\n// changed\n' >>"${test_root}/source/server/go.mod"
expect_atomic_failure 'go.mod digest mismatch' run_prepare
mv "${test_root}/go.mod.good" "${test_root}/source/server/go.mod"

cp "${test_root}/module-list.txt" "${test_root}/module-list.good"
printf 'example.com/unlocked v1.0.0\n' >>"${test_root}/module-list.txt"
expect_atomic_failure 'module-list mismatch' run_prepare
mv "${test_root}/module-list.good" "${test_root}/module-list.txt"

jq '.abi.module_graph.graph_sha256 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' \
  "${test_root}/lock.json" >"${test_root}/bad-stale.json"
bad_id="abi-$(jq -S -c '.abi' "${test_root}/bad-stale.json" | sha256sum | awk '{print $1}')"
jq --arg id "${bad_id}" '.abi_id = $id' "${test_root}/bad-stale.json" >"${test_root}/bad.json"
run_bad_lock() { RUN_LOCK="${test_root}/bad.json" run_prepare; }
expect_atomic_failure 'module-graph mismatch' run_bad_lock

# The explicit native discovery mode may report an unknown graph, but must not
# replace the strict context or produce evidence accepted by the publisher.
cat >"${test_root}/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ $1 == run ]]; shift
if [[ $* == *--entrypoint* ]]; then
  printf 'amd64\n12.2.0\nGNU ld 2.40\nglibc 2.36\n'; exit
fi
environment=() directory=''
while (($#)); do
  case $1 in
    --rm) shift ;;
    --env) environment+=("$2"); shift 2 ;;
    --workdir) directory=$2; shift 2 ;;
    --platform|--user|--volume) shift 2 ;;
    *) shift; break ;;
  esac
done
cd "${directory}"
env "${environment[@]}" "$@"
EOF
chmod +x "${test_root}/bin/docker"
discover() {
  GITHUB_ACTIONS=true GITHUB_SHA=1111111111111111111111111111111111111111 \
  PLUGIN_ABI_GO_IMAGE="$(jq -r '.abi.native.sdk_base' "${test_root}/lock.json")" \
  RUN_LOCK="${test_root}/bad.json" run_prepare --discover "${test_root}/discovery"
}
discover >/dev/null
jq -e --arg graph "$(sha256sum "${test_root}/module-graph.txt" | awk '{print $1}')" '
  .kind == "discovery-only" and .module_graph.graph_sha256 == $graph and
  .native.cc_version == "12.2.0" and (has("abi_id") | not) and (has("sdk") | not)
' "${test_root}/discovery/discovery.json" >/dev/null
[[ ! -e ${test_root}/discovery/plugin-abi.json && ! -e ${test_root}/discovery/build.env ]]
[[ $(cat "${output}/sentinel") == preserve ]]
expect_atomic_failure 'discovery cannot stage' env GITHUB_ACTIONS=true PLUGIN_ABI_STAGE=true \
  scripts/prepare-plugin-abi.sh amd64 --discover "${test_root}/invalid-discovery"
grep -Fq 'graph discovery cannot stage or publish' "${test_root}/stderr"
expect_atomic_failure 'discovery needs CI' env -u GITHUB_ACTIONS \
  scripts/prepare-plugin-abi.sh amd64 --discover "${test_root}/invalid-discovery"
grep -Fq 'graph discovery runs only in GitHub Actions' "${test_root}/stderr"

# Two preparations of the same lock must yield byte-identical context
# metadata. The fake source tree is restamped and rechmodded between the runs,
# because the fetch stub preserves both: without that stimulus the two runs
# would agree for the wrong reason, the same wall-clock second hiding a missing
# normalizer. This is the check that the reproducibility boundary holds; if it
# regresses, every rebuild moves the child digest and the canonical tag probe
# rejects its own re-run.
context_digest() {
  local root=${1:?context root is required}
  LC_ALL=C tar -cf - --sort=name --numeric-owner --owner=0 --group=0 --format=gnu \
    -C "${root}" . | sha256sum | awk '{print $1}'
}

restamp_source() {
  local epoch=$1 mode=$2
  find "${test_root}/source" -depth -exec touch -h -a -m -d "@${epoch}" {} +
  find "${test_root}/source" -type f -exec chmod "${mode}" {} +
  find "${test_root}/editor" -depth -exec touch -h -a -m -d "@${epoch}" {} +
}

first_root=${test_root}/build-first
second_root=${test_root}/build-second
restamp_source 1000000000 0600
RUN_BUILD_ROOT=${first_root} run_prepare >/dev/null
restamp_source 1200000000 0644
RUN_BUILD_ROOT=${second_root} run_prepare >/dev/null

for staged in stage-root gomodcache-root; do
  before=$(context_digest "${first_root}/plugin-abi/${staged}")
  after=$(context_digest "${second_root}/plugin-abi/${staged}")
  [[ ${before} == "${after}" ]] || {
    printf 'prepared %s differs between two runs of the same lock\n' "${staged}" >&2
    diff \
      <(LC_ALL=C find "${first_root}/plugin-abi/${staged}" -printf '%y %m %s %P\n' | LC_ALL=C sort) \
      <(LC_ALL=C find "${second_root}/plugin-abi/${staged}" -printf '%y %m %s %P\n' | LC_ALL=C sort) \
      | head -20 >&2
    exit 1
  }
  for prepared in "${first_root}" "${second_root}"; do
    assert_staged "${prepared}/plugin-abi/${staged}"
  done
done

# Exact fork mode stages the same canonical module with effective source sums.
# Source expectations are locked independently of the selected-module fixture.
fork_module=github.com/example/rulego
fork_version=v0.0.0-20260101120000-aaaaaaaaaaaa
fork_revision=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
fork_sum=h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
fork_mod_sum=h1:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=
printf '\nrequire github.com/rulego/rulego %s\nreplace github.com/rulego/rulego => %s %s\n' \
  "${core_version}" "${fork_module}" "${fork_version}" >>"${test_root}/source/server/go.mod"
printf 'module github.com/rulego/rulego\n\ngo 1.20\n' >"${test_root}/fork.go.mod"
printf 'github.com/rulego/rulego %s => %s %s\ngithub.com/rulego/rulego/server\n' \
  "${core_version}" "${fork_module}" "${fork_version}" >"${test_root}/module-list.txt"
jq --arg mod "$(sha256sum "${test_root}/source/server/go.mod" | awk '{print $1}')" \
  --arg list "$(sha256sum "${test_root}/module-list.txt" | awk '{print $1}')" \
  --arg module "${fork_module}" --arg version "${fork_version}" --arg revision "${fork_revision}" \
  --arg sum "${fork_sum}" --arg gomod "${fork_mod_sum}" '
  .abi.rulego_server.go_mod_sha256=$mod | .abi.module_graph.list_sha256=$list |
  .abi.module_graph.replacements=[{module:.abi.rulego_core.module,
    source:{module:$module,version:$version,revision:$revision,
      repository:("https://"+$module),sum:$sum,goModSum:$gomod}}]
  ' "${test_root}/lock.json" >"${test_root}/fork-lock.json"
refresh_abi_id "${test_root}/fork-lock.json"
fork_config=$(jq '.abi' "${test_root}/fork-lock.json")
jq -n --argjson config "${fork_config}" '
  {Path:"github.com/rulego/rulego/server",Main:true},
  {Path:$config.rulego_core.module,Version:$config.rulego_core.version,
   Replace:($config.module_graph.replacements[0].source|
     {Path:.module,Version:.version,Sum:.sum,GoModSum:.goModSum})}
  ' >"${test_root}/fork-selected.json"
jq -n --argjson config "${fork_config}" '
  {Replace:[{Old:{Path:$config.rulego_core.module},
    New:($config.module_graph.replacements[0].source|{Path:.module,Version:.version})}]}
  ' >"${test_root}/fork-manifest.json"
jq -n --argjson config "${fork_config}" --arg gomod "${test_root}/fork.go.mod" '
  $config.module_graph.replacements[0].source |
  {Path:.module,Version:.version,Sum:.sum,GoModSum:.goModSum,GoMod:$gomod,
    Origin:{VCS:"git",URL:.repository,Hash:.revision}}
  ' >"${test_root}/fork-download.json"
printf 'github.com/rulego/rulego\t%s\tfalse\t%s\t%s\t%s\t%s\n' \
  "${core_version}" "${fork_module}" "${fork_version}" "${fork_sum}" "${fork_mod_sum}" >"${test_root}/fork-modules.tsv"
printf 'github.com/rulego/rulego/server\t\ttrue\t\t\t\t\n' >>"${test_root}/fork-modules.tsv"
RUN_LOCK="${test_root}/fork-lock.json" run_prepare >/dev/null
cmp "${test_root}/fork-modules.tsv" "${output}/manifest/host-modules.tsv"
grep -Fqx "mod download -json ${fork_module}@${fork_version}" "${test_root}/source-download-invocation"
grep -Fq '{{with .Replace}}{{.Sum}}{{end}}' "${test_root}/module-identity-invocation"
grep -Fq '{{with .Replace}}{{.GoModSum}}{{end}}' "${test_root}/module-identity-invocation"
grep -Fqx "CORE_SOURCE_MODULE=${fork_module}" "${output}/manifest/build.env"
cmp "${test_root}/source/server/go.mod" "${output}/stage-root/opt/rulego/source/server/go.mod"
printf 'preserve\n' >"${output}/sentinel"
cp "${test_root}/fork-download.json" "${test_root}/fork-download.good"
run_fork_prepare() { RUN_LOCK="${test_root}/fork-lock.json" run_prepare; }
for mutation in '.Sum="h1:wrong"' '.Origin.URL="https://github.com/other/rulego"' 'del(.Origin)'; do
  jq "${mutation}" "${test_root}/fork-download.good" >"${test_root}/fork-download.json"
  expect_atomic_failure 'independent fork source mismatch' run_fork_prepare
done
cp "${test_root}/fork-download.good" "${test_root}/fork-download.json"

echo 'Plugin ABI source preparation and atomic failure passed'
