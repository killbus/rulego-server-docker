#!/usr/bin/env bash

# Shared by source preparation and both SDK builders. Only preparation uses jq;
# the SDK path needs Go's template engine and awk, already in the locked image.
rulego_module_identity_template='{{.Path}}{{"\t"}}{{.Version}}{{"\t"}}{{.Main}}{{"\t"}}{{with .Replace}}{{.Path}}{{end}}{{"\t"}}{{with .Replace}}{{.Version}}{{end}}{{"\t"}}{{if .Replace}}{{with .Replace}}{{.Sum}}{{end}}{{else}}{{.Sum}}{{end}}{{"\t"}}{{if .Replace}}{{with .Replace}}{{.GoModSum}}{{end}}{{else}}{{.GoModSum}}{{end}}'

rulego_validate_core_source() {
  jq -e '
    def exact_keys($expected_keys): (keys | sort) == ($expected_keys | sort);
    def h1: type == "string" and length == 47 and test("^h1:[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$");
    # Go x/mod/module/pseudo.go defines five forms: no-tag, post-release
    # and post-prerelease, with +incompatible on the latter two. Other
    # prerelease tags are outside this stable-tag/pseudo-version contract.
    def source_version($revision):
      "(0|[1-9][0-9]*)" as $number |
      "(0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)" as $identifier |
      ("v" + $number + "[.]" + $number + "[.]" + $number) as $base |
      "[0-9]{14}-[0-9a-f]{12}" as $stamp |
      (test("^" + $base + "$") or
       ((test("^v" + $number + "[.]0[.]0-" + $stamp + "$") or
         test("^" + $base + "-0[.]" + $stamp + "([+]incompatible)?$") or
         test("^" + $base + "-" + $identifier + "([.]" + $identifier + ")*[.]0[.]" + $stamp + "([+]incompatible)?$")) and
        (rtrimstr("+incompatible") | endswith($revision[0:12]))));
    (.abi // .) as $config | $config.module_graph.replacements as $maps |
    ($maps | type == "array") and
    ($maps == [] or (($maps | length) == 1 and
      ($maps[0] | exact_keys(["module", "source"])) and
      $maps[0].module == $config.rulego_core.module and
      ($maps[0].source | . as $source |
        exact_keys(["module", "version", "repository", "revision", "sum", "goModSum"]) and
        (.module | type == "string" and test("^github\\.com/[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$") and (test("[[:space:]]") | not)) and
        .module != $config.rulego_core.module and
        .repository == ("https://" + .module) and
        (.revision | type == "string" and length == 40 and test("^[0-9a-f]{40}$")) and
        (.version | type == "string" and (test("[[:space:]]") | not) and source_version($source.revision)) and
        (.sum | h1) and (.goModSum | h1))))
  ' "$1" >/dev/null
}

rulego_verify_selected_core() {
  local config=$1 selected=$2
  jq -se --argjson config "${config}" '
    $config.module_graph.replacements as $maps |
    map(select(.Path == $config.rulego_core.module)) as $core |
    ($core | length) == 1 and $core[0].Main != true and
    $core[0].Version == $config.rulego_core.version and
    if $maps == [] then map(select(.Replace != null)) == []
    else $maps[0].source as $source |
      (map(select(.Replace != null)) | length) == 1 and
      $core[0].Replace.Path == $source.module and
      $core[0].Replace.Version == $source.version and
      $core[0].Replace.Sum == $source.sum and
      $core[0].Replace.GoModSum == $source.goModSum and
      $core[0].Replace.Replace == null and $core[0].Replace.Main != true
    end
  ' "${selected}" >/dev/null
}

rulego_verify_core_manifest() {
  local config=$1 manifest=$2
  jq -e --argjson config "${config}" '
    $config.module_graph.replacements[0] as $map |
    (.Replace | length) == 1 and
    .Replace[0].Old.Path == $map.module and
    ((.Replace[0].Old.Version // "") == "" or
     .Replace[0].Old.Version == $config.rulego_core.version) and
    .Replace[0].New.Path == $map.source.module and
    .Replace[0].New.Version == $map.source.version
  ' "${manifest}" >/dev/null
}

rulego_verify_source_download() {
  local config=$1 download=$2 go_mod
  jq -e --argjson config "${config}" '
    $config.module_graph.replacements[0].source as $source |
    .Error == null and .Replace == null and
    .Path == $source.module and .Version == $source.version and
    .Sum == $source.sum and .GoModSum == $source.goModSum and
    .Origin.VCS == "git" and .Origin.URL == $source.repository and
    .Origin.Hash == $source.revision and
    (.GoMod | type == "string" and length > 0)
  ' "${download}" >/dev/null || return 1
  go_mod=$(jq -er '.GoMod' "${download}" | tr -d '\r')
  [[ -f ${go_mod} ]] || return 1
  awk -v module="$(jq -er '.rulego_core.module' <<<"${config}" | tr -d '\r')" '
    $1 == "module" { count++; path=$2; gsub(/^"|"$/, "", path); if (path != module) bad=1 }
    END { exit (count != 1 || bad) }
  ' "${go_mod}"
}

# A replacement belongs to the preceding dep line, never to a separate grep
# anywhere in the binary. Canonical mode still checks the original version;
# fork mode also checks the exact effective source version and content sum.
rulego_verify_binary_core() {
  local build_info=$1
  awk -v module="${CORE_MODULE}" -v version="${CORE_VERSION}" \
    -v source_module="${CORE_SOURCE_MODULE:-}" -v source_version="${CORE_SOURCE_VERSION:-}" \
    -v source_sum="${CORE_SOURCE_SUM:-}" '
    {
      kind=$1
      if (kind == "=>") {
        if (preceding == module) {
          replacements++
          if (source_module == "" || NF != 4 || $2 != source_module ||
              $3 != source_version || $4 != source_sum) bad=1
        }
        preceding=""
      } else {
        preceding=""
        if (kind == "dep") {
          preceding=$2
          if ($2 == module) { cores++; if ($3 != version) bad=1 }
        }
      }
    }
    END { exit (bad || cores != 1 || replacements != (source_module == "" ? 0 : 1)) }
  ' "${build_info}"
}
