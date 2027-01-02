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

abi_id_v0=abi-23e7659184e3d19d026ec7398ec59c3a70d4beac97296343d8de6c2e1f85741e
recipe_id_v0=recipe-7c8d04731325ab60b622e87e86798321c093165c1ed96ca09b9a38231bb71ed3
lock_digest_v0=sha256:2b59550965d5010af9e617d14829dbf8573b2015c8f4edd9fc5c7c42243409f8
manifest_digest_v0=sha256:f3c80eacccb7cbe27a21033d915412a7500b509a804f5985ec8c6817fd70e8d5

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
  sha256:d27bb6bc81fe9514fc69a6232856dbf82fd826b4b14cf80f78b0a50a7ccbb75b \
  "${manifest_digest_v0}"
vector amd64-runner \
  '.distribution.release.ci.runners.amd64 = "ubuntu-24.04-alt"' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:a90fd179871182efdcb38b0042b1c0aa8c4de96311b78de2c0fc00f7257834c8 \
  "${manifest_digest_v0}"
vector sdk-repository \
  '.distribution.release.sdk_image = "rulego-plugin-sdk-alt"' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:c8e0aac11c995863d944652e273de3ee0de943d895ca60b0d72d24b2ac746332 \
  "${manifest_digest_v0}"
vector runtime-repository \
  '.distribution.release.runtime_image = "rulego-server-alt"' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:b40c7ab5417c33f31c6c5b8ed28444ebb7c0891e70480e1caa62ee5f0a520ee4 \
  "${manifest_digest_v0}"
vector previous-sdk-index \
  '.distribution.compatibility.previous_sdk.index_digest =
     "sha256:0000000000000000000000000000000000000000000000000000000000000001"' \
  stable stable \
  "${abi_id_v0}" "${recipe_id_v0}" \
  sha256:99e0b887d8597abde4c104fdb55e7d8e4c182930666c2acaed7ba454213a2fb9 \
  "${manifest_digest_v0}"

# Recipe inputs: abi_id stays, recipe_id moves.
vector embedded-manifest-path \
  '.distribution.recipe.manifest_path = "/other/plugin-abi.json"' \
  stable changes \
  "${abi_id_v0}" recipe-480f41ed50460d8c98864d87182a0037199aa8728c15767cfd57755a6492dfb4 \
  sha256:06c60c90da693c2b6e09ad81c5a52b5c00ac47e4424c63844f0f249cb38c8769 \
  "${manifest_digest_v0}"
vector reproducible-epoch \
  '.distribution.recipe.reproducible_epoch = 1700000001' \
  stable changes \
  "${abi_id_v0}" recipe-93ed6f3773d7803b26c4fdaeb8a020a5a0350923f0a132b5e6ab4e3aab31e82f \
  sha256:92f503370bade6dfd6cab40f00dffa71e773323003b54293a514a2ca49519c33 \
  "${manifest_digest_v0}"
vector editor-asset-digest \
  '.distribution.recipe.editor_payload.asset.sha256 =
     "0000000000000000000000000000000000000000000000000000000000000001"' \
  stable changes \
  "${abi_id_v0}" recipe-09a9c4c81170a15455d118f8a3c51758f192b592f8e42559397d24e56b6874d3 \
  sha256:4f07ef37dd264cee968780f51df3c9ebb678da867b7f2e54184d49396051f106 \
  "${manifest_digest_v0}"

# ABI inputs: abi_id moves, recipe_id stays.
vector go-version '.abi.go.version = "1.25.1"' \
  changes stable \
  abi-ca8bf26f70308855912cae3c972c31ee77aefe909d261b67531b59ef24a2950a "${recipe_id_v0}" \
  sha256:aa3c57f292dcf01ff5fb0f3297584136842ab4189848f164a026ae4228542f72 \
  sha256:61f19ba77c5167906e0d28a4f02f52e7072384fece36b3ef47cf4cfbb0abfa0a
vector module-graph-list-digest \
  '.abi.module_graph.list_sha256 =
     "0000000000000000000000000000000000000000000000000000000000000001"' \
  changes stable \
  abi-48a9a73c10d662245e3516288bcc35173d8db5976a41c2df19363d60ad4f435e "${recipe_id_v0}" \
  sha256:d666343d0cda3e60804d805d2a5aab92ee3bb79fa5b9a5d9be432e435cfbc5dc \
  sha256:50da5b3a4b09f6ef0eda7ed64576785d77fc5503f20f04584960bf3a4a9b6561
vector server-revision \
  '.abi.rulego_server.revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
  changes stable \
  abi-6c205debc4d4221a3a0f1b417dc75eedb60c4c96bc419c9100579d60d68a32dc "${recipe_id_v0}" \
  sha256:c234424c96363f57379e31ac1d5c33b0f6e3013a71d7c6284eaa7d4f781158ff \
  sha256:6f6204bf5a96fe76f396a1b8dbeaa039c84d53d401d3af09eeb5fafa58444eb6
vector core-revision \
  '.abi.rulego_core.revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
  changes stable \
  abi-9750aa2a3585b8e0db5d66e54b6905f67b5ae94e5e515079f1f1d48a59d8b086 "${recipe_id_v0}" \
  sha256:ad42c2a1aeea54d80e9908ac8e15d82bb7e8ed471527141e9dc1f2beb8dc5a11 \
  sha256:54d3c6c31cf52bfb4f3f422249f0fea32a055c9a8c4e969d657c5b7b2e84231d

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
jq -e --arg abi "${abi_id_v0}" --arg recipe "${recipe_tag}" '
  (keys | sort) == ["runtime","sdk"] and
  .sdk == ("rulego-plugin-sdk:" + $abi + "-r" + $recipe) and
  (.runtime | keys | sort) == ["ai-plugin","all-plugin","plugin"] and
  (.runtime | all(.[]; .canonical != null and .alias != null)) and
  .runtime["plugin"].canonical == ("rulego-server:v1.1.0-plugin-r" + $recipe + "-111111111111") and
  .runtime["plugin"].alias == "rulego-server:v1.1.0-plugin" and
  .runtime["ai-plugin"].canonical == ("rulego-server:v1.1.0-ai-plugin-r" + $recipe + "-111111111111") and
  .runtime["ai-plugin"].alias == "rulego-server:v1.1.0-ai-plugin" and
  .runtime["all-plugin"].canonical == ("rulego-server:v1.1.0-all-plugin-r" + $recipe + "-111111111111") and
  .runtime["all-plugin"].alias == "rulego-server:v1.1.0-all-plugin"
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
