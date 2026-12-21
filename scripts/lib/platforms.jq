# Image-index platform handling for the base-pin checks: the one implementation behind
# scripts/lib/platforms.sh, used by tests/test-chained-bases-reachable.sh, the FROM-pin step in
# .github/workflows/validate-base-pins.yml and .github/workflows/base-drift.yml.
# Tests: tests/test-platforms-lib.sh. Needs jq >= 1.6 (include, $ARGS, IN); no regex builtins.

# canonical: platform object {os, architecture, variant?} -> "os/arch[/variant]", spelled the way
# containerd's platforms.Normalize spells it, so equivalent platforms compare equal:
#   aarch64 -> arm64; x86_64, x86-64 -> amd64
#   arm64 with variant v8, 8 or v8.0 -> arm64 (v8 is arm64's default variant)
#   arm with no variant or 7 -> arm/v7; arm with 5, 6 or 8 -> arm/v5, arm/v6, arm/v8
#   amd64 with variant v1 -> amd64
# Everything is lowercased; any other variant is kept as is.
def canonical:
  (.os | ascii_downcase) as $os
  | (.architecture | ascii_downcase) as $a
  | (.variant // "" | ascii_downcase) as $v
  | if $a == "arm64" or $a == "aarch64" then
      ["arm64", (if $v == "v8" or $v == "8" or $v == "v8.0" then "" else $v end)]
    elif $a == "amd64" or $a == "x86_64" or $a == "x86-64" then
      ["amd64", (if $v == "v1" then "" else $v end)]
    elif $a == "arm" then
      ["arm", (if $v == "" or $v == "7" then "v7"
               elif $v == "5" or $v == "6" or $v == "8" then "v" + $v
               else $v end)]
    else [$a, $v] end
  | [$os, .[0]] + (if .[1] == "" then [] else [.[1]] end)
  | join("/");

# canonical_platform($side): "os/arch[/variant]" string -> canonical form. Errors on anything
# else, naming $side ("wanted" for a platform from image.yaml, "index" for one from the registry's
# index) so the caller's message blames the right source.
def canonical_platform($side):
  split("/") as $p
  | if ($p | length) < 2 or ($p | length) > 3 or any($p[]; . == "")
    then error("invalid \($side) platform \"\(.)\" (want os/arch[/variant])")
    else {os: $p[0], architecture: $p[1], variant: ($p[2] // "")} | canonical end;

# is_attestation: an index entry that is not a runnable image: buildx provenance/SBOM manifests,
# listed as unknown/unknown and annotated vnd.docker.reference.type=attestation-manifest.
def is_attestation:
  (.platform.os == "unknown" and .platform.architecture == "unknown")
  or ((.annotations | type) == "object"
      and .annotations["vnd.docker.reference.type"] == "attestation-manifest");

# index_platforms: manifest JSON -> sorted, unique runnable platforms of an image index, each
# "os/arch[/variant]" exactly as the index spells it (variant only when non-empty). Attestation
# entries and entries without an os and architecture are left out.
# Errors (fail-closed): not an index or an empty one; no runnable entry left.
def index_platforms:
  if type == "object" and (.manifests | type) == "array" and (.manifests | length) > 0 then
    [ .manifests[]
      | select(type == "object" and (.platform | type) == "object")
      | select(is_attestation | not)
      | .platform
      | select((.os | type) == "string" and .os != ""
               and (.architecture | type) == "string" and .architecture != "")
      | [.os, .architecture]
        + (if (.variant | type) == "string" and .variant != "" then [.variant] else [] end)
      | join("/") ]
    | unique
    | if length == 0
      then error("lists no runnable platforms (only attestation or unknown entries)")
      else . end
  else error("is not a non-empty image index") end;
