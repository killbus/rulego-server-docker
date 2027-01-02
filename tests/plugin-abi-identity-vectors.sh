#!/usr/bin/env bash
# Golden identity vectors for the split identity model.
#
#   abi_id    = "abi-"    + sha256(jq -S -c '.abi' | tr -d CR)
#   recipe_id = "recipe-" + sha256(jq -S -c '.distribution.recipe' | tr -d CR)
#
# The expected values are frozen literals, not recomputations of themselves. The shipped lock
# must canonicalize to the two frozen domain files, and each vector pins the exact identity,
# recipe, whole-lock digest and embedded-manifest digest. Direction is asserted separately:
# ABI inputs move `abi_id`, recipe inputs move `recipe_id`, and distribution policy moves neither.

set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd -- "${script_dir}/.." && pwd)
cd "${repository_root}"

# shellcheck source=tests/helpers.sh
source "${script_dir}/helpers.sh"
test_tmp_base=$(fixture_tmp_root)
test_root=$(mktemp -d "${test_tmp_base}/plugin-abi-identity-vectors.XXXXXX")
trap 'cleanup_fixture "${test_tmp_base}" "${test_root}" plugin-abi-identity-vectors' EXIT

die() {
  printf '%s\n' "$1" >&2
  exit 1
}

canonical_abi_bytes() {
  jq -S -c '.abi' "${1}" | tr -d '\r'
}

canonical_recipe_bytes() {
  jq -S -c '.distribution.recipe' "${1}" | tr -d '\r'
}

canonical_lock_bytes() {
  jq -S -c '.' "${1}" | tr -d '\r'
}

canonical_manifest_bytes() {
  jq -S -c '{abi_id, abi}' "${1}" | tr -d '\r'
}

hex_of() {
  sha256sum | awk '{print $1}'
}

abi_of_lock() {
  printf 'abi-%s\n' "$(canonical_abi_bytes "${1}" | hex_of)"
}

recipe_of_lock() {
  printf 'recipe-%s\n' "$(canonical_recipe_bytes "${1}" | hex_of)"
}

lock_digest_of() {
  printf 'sha256:%s\n' "$(canonical_lock_bytes "${1}" | hex_of)"
}

manifest_digest_of() {
  printf 'sha256:%s\n' "$(canonical_manifest_bytes "${1}" | hex_of)"
}

domain=tests/fixtures/plugin-abi-identity/domain.canonical
recipe_domain=tests/fixtures/plugin-abi-identity/recipe.canonical
[[ -f ${domain} && -f ${recipe_domain} ]] ||
  die 'the frozen identity domains are missing'

abi_id_v0=abi-3edad177caf9d1d5d2b6f929c370be135db61f6348e0beca6fe0f80799157755
recipe_id_v0=recipe-5d6a5a801f646725d0e8ef286bfdf5c7c2998fd9fe6fa81b7285a48cfb12d1fe
lock_digest_v0=sha256:628e46f3f50cb0b006f3701df0e73884988bc8b5e73f9b4177ba5b60ffeeb027
manifest_digest_v0=sha256:d1fbe3a5e6b04c5fe8de1879e1e4968040d10ef3277c70825862c4b3393fa8f8

cmp -s <(canonical_abi_bytes plugin-abi.lock) "${domain}" ||
  die 'the shipped lock no longer canonicalizes to the frozen ABI domain'
cmp -s <(canonical_recipe_bytes plugin-abi.lock) "${recipe_domain}" ||
  die 'the shipped lock no longer canonicalizes to the frozen recipe domain'
[[ $(abi_of_lock plugin-abi.lock) == "${abi_id_v0}" ]] ||
  die 'the ABI identity of the shipped lock moved off its frozen value'
[[ $(recipe_of_lock plugin-abi.lock) == "${recipe_id_v0}" ]] ||
  die 'the recipe identity of the shipped lock moved off its frozen value'
[[ $(scripts/plugin-abi.sh render id) == "${abi_id_v0}" ]] ||
  die 'scripts/plugin-abi.sh render id disagrees with the frozen ABI identity'
[[ $(scripts/plugin-abi.sh render recipe-id) == "${recipe_id_v0}" ]] ||
  die 'scripts/plugin-abi.sh render recipe-id disagrees with the frozen recipe identity'
[[ $(scripts/plugin-abi.sh render lock-digest) == "${lock_digest_v0}" ]] ||
  die 'scripts/plugin-abi.sh render lock-digest disagrees with the frozen canonical lock'
[[ $(scripts/plugin-abi.sh render manifest-digest) == "${manifest_digest_v0}" ]] ||
  die 'scripts/plugin-abi.sh render manifest-digest disagrees with the frozen identity document'

# vector <name> <filter> <abi stable|changes> <recipe stable|changes>
#        <expected abi> <expected recipe> <expected lock> <expected manifest>
vector() {
  local name=$1 filter=$2 abi_expectation=$3 recipe_expectation=$4
  local expected_abi=$5 expected_recipe=$6 expected_lock=$7 expected_manifest=$8
  local actual_abi actual_recipe actual_lock actual_manifest
  jq "${filter}" plugin-abi.lock >"${test_root}/${name}.json" 2>"${test_root}/${name}.jq" ||
    die "${name}: mutation rejected by jq: $(cat "${test_root}/${name}.jq")"
  jq --arg abi "$(abi_of_lock "${test_root}/${name}.json")" \
    --arg recipe "$(recipe_of_lock "${test_root}/${name}.json")" \
    '.abi_id = $abi | .recipe_id = $recipe' \
    "${test_root}/${name}.json" >"${test_root}/${name}.stamped.json"
  PLUGIN_ABI_LOCK=${test_root}/${name}.stamped.json \
    scripts/plugin-abi.sh validate --candidate >"${test_root}/${name}.validate" 2>&1 ||
    die "${name}: not a legal lock: $(tail -n 1 "${test_root}/${name}.validate")"
  actual_abi=$(abi_of_lock "${test_root}/${name}.stamped.json")
  actual_recipe=$(recipe_of_lock "${test_root}/${name}.stamped.json")
  actual_lock=$(lock_digest_of "${test_root}/${name}.stamped.json")
  actual_manifest=$(manifest_digest_of "${test_root}/${name}.stamped.json")

  [[ ${actual_abi} == "${expected_abi}" ]] ||
    die "${name}: ABI identity moved off its frozen value: ${actual_abi}"
  [[ ${actual_recipe} == "${expected_recipe}" ]] ||
    die "${name}: recipe identity moved off its frozen value: ${actual_recipe}"
  [[ ${actual_lock} == "${expected_lock}" ]] ||
    die "${name}: whole-lock digest moved off its frozen value: ${actual_lock}"
  [[ ${actual_manifest} == "${expected_manifest}" ]] ||
    die "${name}: embedded document moved off its frozen value: ${actual_manifest}"
  [[ ${expected_lock} != "${lock_digest_v0}" ]] ||
    die "${name}: the mutation did not change the lock file, so the vector measures nothing"

  case ${abi_expectation} in
    stable)
      [[ ${expected_abi} == "${abi_id_v0}" ]] || die "${name}: stable vector moved abi_id"
      [[ ${expected_manifest} == "${manifest_digest_v0}" ]] ||
        die "${name}: a field outside the ABI domain moved the embedded document"
      ;;
    changes)
      [[ ${expected_abi} != "${abi_id_v0}" ]] || die "${name}: ABI vector left abi_id unchanged"
      [[ ${expected_manifest} != "${manifest_digest_v0}" ]] ||
        die "${name}: ABI vector left the embedded document unchanged"
      ;;
    *) die "${name}: unknown ABI expectation: ${abi_expectation}" ;;
  esac
  case ${recipe_expectation} in
    stable)
      [[ ${expected_recipe} == "${recipe_id_v0}" ]] || die "${name}: stable vector moved recipe_id"
      ;;
    changes)
      [[ ${expected_recipe} != "${recipe_id_v0}" ]] || die "${name}: recipe vector left recipe_id unchanged"
      ;;
    *) die "${name}: unknown recipe expectation: ${recipe_expectation}" ;;
  esac
}

# Distribution policy: neither identity moves, and the embedded document does not move either.
# The Ready baseline becomes measurement with null ceilings;
# the whole-lock non-noop assertion above prevents a vacuous policy vector.
vector release-measurement \
  '.distribution.release.state = "measurement"
     | (.distribution.release.size_limits[] | .sdk.compressed, .sdk.uncompressed,
        .runtime[].compressed, .runtime[].uncompressed) = null' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:d06ec9bc44b5ffc2cb1b6f55e0220fc4a7720e05a7f2797ed37ea5d18b1443bc \
  "${manifest_digest_v0}"
vector amd64-runner \
  '.distribution.release.ci.runners.amd64 = "ubuntu-24.04-alt"' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:a9ed36332bd52fecdf8391bd76ba6fd7607feb7b6a235f7ea43c246786442f2f \
  "${manifest_digest_v0}"
vector sdk-repository \
  '.distribution.release.sdk_image = "rulego-plugin-sdk-alt"' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:c128a08a0658a0bd1f999e718ee53aa08004990c9393f608cc824d64e6426033 \
  "${manifest_digest_v0}"
vector runtime-repository \
  '.distribution.release.runtime_image = "rulego-server-alt"' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:d904b5fe309cc05488ced8271036527460c376fba4ded05b3a5eee341928e6bc \
  "${manifest_digest_v0}"
vector previous-sdk-index \
  '.distribution.compatibility.previous_sdk.index_digest =
     "sha256:0000000000000000000000000000000000000000000000000000000000000001"' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:bc526f9adf9c1548f1032d4de889b7b133ac571ec3f67d20a0bc929c9a621852 \
  "${manifest_digest_v0}"

# Recipe inputs: abi_id stays, recipe_id moves.
vector embedded-manifest-path \
  '.distribution.recipe.manifest_path = "/other/plugin-abi.json"' \
  stable changes \
  "${abi_id_v0}" recipe-47eec4a59f181a8c2568cecec120c7447dbe9bbf65e9d99ba0f7564b55d84b91 \
  sha256:b2824a6770d165f4914868058feb60ce63d5e4074fec3ec463fe96c8209ea8d2 \
  "${manifest_digest_v0}"
vector reproducible-epoch \
  '.distribution.recipe.reproducible_epoch = 1700000001' \
  stable changes \
  "${abi_id_v0}" recipe-00edbdaeb3e62c008c3f01d6d82b73eb3a0c47fc25fa698be84d2aa86de6f201 \
  sha256:2fb508b3192569347b0f476411f90ffc605f13b53ef050d4862db4ac173a3dca \
  "${manifest_digest_v0}"
vector editor-asset-digest \
  '.distribution.recipe.editor_payload.asset.sha256 =
     "0000000000000000000000000000000000000000000000000000000000000001"' \
  stable changes \
  "${abi_id_v0}" recipe-19b4c37105d94b9ec2f45a58e7bc3cc540f1752fa655df549beeac9facc1404a \
  sha256:6b5ce1b16b8785f4ffce95f0e1661c674433e69c76506ad2509b4f615c2b623e \
  "${manifest_digest_v0}"

# ABI inputs: abi_id moves, recipe_id stays.
vector go-version '.abi.go.version = "1.25.1"' \
  changes stable \
  abi-81c1a0090ce78a68c5bfdac22e32ef5a56a38f2b8336e0763424b329bf627d24 "${recipe_id_v0}" \
  sha256:449697e07afb9312abe83abb5227677bc53c9cf08c9aaab415b7caa06c3f64f8 \
  sha256:e208fbaa72245a8c3c30a37940d71114f2263acaf54cb74e829465e55ca974cf
vector module-graph-list-digest \
  '.abi.module_graph.list_sha256 =
     "0000000000000000000000000000000000000000000000000000000000000001"' \
  changes stable \
  abi-7888cd0a937a218d7cdbd173a278ca77eaa41ff6b5d576ac433c980c3d943827 "${recipe_id_v0}" \
  sha256:86b1a70675e5188b59b0e8303146e2f1a35ef5b0a186f843e6a9bbbf6ef2413d \
  sha256:4dce58eb26bdd1b185c564e4d7ab8d5f0146ba791e3a9fb4d8b7528385442a8d
vector server-revision \
  '.abi.rulego_server.revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
  changes stable \
  abi-a22e7b71cad49d0d7f839cd3466f62e05433573e3ed89db92113062ed8e778ec "${recipe_id_v0}" \
  sha256:74674cd05cd76fc8efbe64f3a6584100a7e3394848e18b0a1d70b5fefed74d4e \
  sha256:ffd985847cf20895f7c2e71c4fb4164109855a9a934c87b51b8fbfe2de4fc0eb
vector core-revision \
  '.abi.rulego_core.revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
  changes stable \
  abi-d14b9ae08005cfd92137e9cbc41de248369d02035d28956637953a46c91339ab "${recipe_id_v0}" \
  sha256:20a37ea70ac56d0abc16758aacd489d4d4930fdd17514f5362603b507ec77506 \
  sha256:51ab274f22bb1669183616cea8070c2011f52edaadba834618b407180c5687c7

# The schema keeps distribution out of `.abi`; a lock that reintroduces any removed field is a
# contract regression, not a harmless addition.
jq -e '(.abi.build | has("hosts") | not) and
  (.abi.build | has("plugin_symbol") | not) and
  (.abi.build | has("plugin_workspace") | not) and
  (.abi | has("packaging") | not) and
  (.abi.rulego_server | has("module") | not)' plugin-abi.lock >/dev/null ||
  die 'a field removed from the ABI identity has returned to .abi'
jq -e '.distribution.hosts == [
  {"id":"plugin","tags":[],"tag_suffix":"-plugin"},
  {"id":"ai-plugin","tags":["with_ai"],"tag_suffix":"-ai-plugin"},
  {"id":"all-plugin","tags":["with_all"],"tag_suffix":"-all-plugin"}
]' plugin-abi.lock >/dev/null || die 'the distribution host list is not the three locked peers'

ready=${test_root}/ready.json
jq '.distribution.release.state = "ready" |
  (.distribution.release.size_limits[] | .sdk.compressed, .sdk.uncompressed,
    .runtime[].compressed, .runtime[].uncompressed) = 1' plugin-abi.lock >"${ready}"
PLUGIN_ABI_LOCK=${ready} scripts/plugin-abi.sh validate --release
recipe_tag=${recipe_id_v0#recipe-}
recipe_tag=${recipe_tag:0:12}
name_revision=1111111111111111111111111111111111111111
tags=$(PLUGIN_ABI_LOCK=${ready} PLUGIN_ABI_NAME_REVISION=${name_revision} \
  scripts/plugin-abi.sh render tags)
jq -e --arg abi "${abi_id_v0}" --arg recipe "${recipe_tag}" \
  --arg version "$(jq -er '.abi.rulego_server.release_version' plugin-abi.lock)" '
  (keys | sort) == ["runtime","sdk"] and
  .sdk == ("rulego-plugin-sdk:" + $abi + "-r" + $recipe) and
  (.runtime | keys | sort) == ["ai-plugin","all-plugin","plugin"] and
  (.runtime | all(.[]; .canonical != null and .alias != null)) and
  .runtime["plugin"].canonical == ("rulego-server:" + $version + "-plugin-r" + $recipe + "-111111111111") and
  .runtime["plugin"].alias == ("rulego-server:" + $version + "-plugin") and
  .runtime["ai-plugin"].canonical == ("rulego-server:" + $version + "-ai-plugin-r" + $recipe + "-111111111111") and
  .runtime["ai-plugin"].alias == ("rulego-server:" + $version + "-ai-plugin") and
  .runtime["all-plugin"].canonical == ("rulego-server:" + $version + "-all-plugin-r" + $recipe + "-111111111111") and
  .runtime["all-plugin"].alias == ("rulego-server:" + $version + "-all-plugin")
' <<<"${tags}" >/dev/null || die 'the rendered tag plan is not one SDK plus three canonical/alias pairs'
if grep -Fq 'latest-plugin' <<<"${tags}"; then
  die 'the tag plan invented a latest-plugin name'
fi

tags_none=$(PLUGIN_ABI_LOCK=${ready} PLUGIN_ABI_NAME_REVISION=none \
  scripts/plugin-abi.sh render tags --candidate)
jq -e --arg abi "${abi_id_v0}" --arg recipe "${recipe_tag}" '
  .sdk == ("rulego-plugin-sdk:" + $abi + "-r" + $recipe) and
  (.runtime | all(.[]; .canonical == null and .alias != null))
' <<<"${tags_none}" >/dev/null || die 'the pre-build render must name no canonical runtime'

# The SDK environment and labels are bytes inside the images. They carry the identity document's
# digest, not the whole-lock digest, and they carry no host distribution identity.
sdk_env=$(scripts/plugin-abi.sh render sdk-env amd64)
grep -Fq 'ABI_MANIFEST_DIGEST=' <<<"${sdk_env}" ||
  die 'the SDK build environment no longer carries the digest of what the image embeds'
if grep -Fq 'LOCK_DIGEST=' <<<"${sdk_env}"; then
  die 'the whole-lock digest is back inside the SDK build environment'
fi
if grep -Eq '^(HOST_ID|HOST_TAGS|HOST_VARIANTS|SERVER_REVISION|PLUGIN_WORKSPACE)=' <<<"${sdk_env}"; then
  die 'host distribution identity is back inside the SDK build environment'
fi

sdk_labels=$(scripts/plugin-abi.sh render metadata plugin-sdk amd64)
jq -e --arg recipe "${recipe_id_v0}" '
  ."io.rulego.recipe.id" == $recipe and
  (has("io.rulego.host") | not) and
  (has("io.rulego.abi.lock.digest") | not)
' <<<"${sdk_labels}" >/dev/null || die 'the SDK label set reached outside the split identity'
runtime_labels=$(scripts/plugin-abi.sh render metadata plugin-runtime amd64 ai-plugin)
jq -e '."io.rulego.host" == "ai-plugin" and
  ."io.rulego.host.tags" == "with_ai" and
  (has("io.rulego.abi.host") | not)' <<<"${runtime_labels}" >/dev/null ||
  die 'the runtime label set does not describe its host distribution identity'

grep -Eq 'sha256:.*sha256sum /abi-manifest\.json.*= "\$\{ABI_MANIFEST_DIGEST\}"' Dockerfile.plugin-sdk ||
  die 'the SDK recipe no longer compares the shipped manifest to the identity-document digest'

printf 'Plugin ABI identity vectors: 12 vectors and the tag plan held.\n'
