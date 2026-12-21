# Image-index platform handling for the base-pin checks: the one implementation behind
# scripts/lib/platforms.sh, used by tests/test-chained-bases-reachable.sh, the FROM-pin step in
# .github/workflows/validate-base-pins.yml and .github/workflows/base-drift.yml.
# Tests: tests/test-platforms-lib.sh. Needs jq >= 1.6 (include, $ARGS, IN); no regex builtins.

# canonical: platform object {os, architecture, variant?} -> "os/arch[/variant]", spelled the way
# containerd's platforms.Normalize spells it, so equivalent platforms compare equal. Mirrors
# normalizeOS and normalizeArch in containerd/platforms database.go at v1.0.0-rc.5 (unchanged on
# its main branch, 848e010, as of 2026-12-21):
#   os macos -> darwin
#   i386 -> 386, variant cleared
#   x86_64, x86-64 -> amd64; amd64 with variant v1 -> amd64
#   aarch64 -> arm64; arm64 with variant 8, v8 or v8.0 -> arm64 (v8 is arm64's default variant);
#     arm64 with variant 9, 9.0 or v9.0 -> arm64/v9
#   armhf -> arm/v7 and armel -> arm/v6, whatever the variant
#   arm with no variant or 7 -> arm/v7; arm with 5, 6 or 8 -> arm/v5, arm/v6, arm/v8
# Everything is lowercased; any other variant is kept as is. containerd's empty os (meaning the
# host's) has no counterpart: an empty os is never valid here.
def canonical:
  (.os | ascii_downcase | if . == "macos" then "darwin" else . end) as $os
  | (.architecture | ascii_downcase) as $a
  | (.variant // "" | ascii_downcase) as $v
  | if $a == "i386" then ["386", ""]
    elif $a == "amd64" or $a == "x86_64" or $a == "x86-64" then
      ["amd64", (if $v == "v1" then "" else $v end)]
    elif $a == "arm64" or $a == "aarch64" then
      ["arm64", (if $v == "8" or $v == "v8" or $v == "v8.0" then ""
                 elif $v == "9" or $v == "9.0" or $v == "v9.0" then "v9"
                 else $v end)]
    elif $a == "armhf" then ["arm", "v7"]
    elif $a == "armel" then ["arm", "v6"]
    elif $a == "arm" then
      ["arm", (if $v == "" or $v == "7" then "v7"
               elif $v == "5" or $v == "6" or $v == "8" then "v" + $v
               else $v end)]
    else [$a, $v] end
  | [$os, .[0]] + (if .[1] == "" then [] else [.[1]] end)
  | join("/");

# component_problem: one platform component (os, architecture or variant) -> null when it is a
# non-empty string without whitespace, control characters or "/", else what is wrong with it.
# Platforms travel as "os/arch[/variant]" strings, space-separated in a list, so a component with
# a space or a "/" would read as another platform or another component. Code points, not regex.
def component_problem:
  if type != "string" then "is not a string"
  elif . == "" then "is empty"
  elif any(explode[]; . <= 32 or . == 127) then "contains whitespace or a control character"
  elif any(explode[]; . == 47) then "contains \"/\""
  else null end;

# canonical_platform($side): "os/arch[/variant]" string -> canonical form. Errors on anything
# else (a part that is empty or fails component_problem), naming $side ("wanted" for a platform
# from image.yaml, "index" for one from the registry's index) so the caller's message blames the
# right source. The platform is shown as JSON, so a tab or newline in it is visible.
def canonical_platform($side):
  split("/") as $p
  | if ($p | length) < 2 or ($p | length) > 3 or any($p[]; component_problem != null)
    then error("invalid \($side) platform \(tojson) (want os/arch[/variant] without whitespace)")
    else {os: $p[0], architecture: $p[1], variant: ($p[2] // "")} | canonical end;

# is_attestation: an index entry that is not a runnable image: buildx provenance/SBOM manifests,
# listed as unknown/unknown and annotated vnd.docker.reference.type=attestation-manifest.
def is_attestation:
  ((.platform | type) == "object"
   and .platform.os == "unknown" and .platform.architecture == "unknown")
  or ((.annotations | type) == "object"
      and .annotations["vnd.docker.reference.type"] == "attestation-manifest");

# entry_platform($i): the .platform of index entry manifests[$i] -> "os/arch[/variant]" exactly as
# the index spells it, or nothing when the entry has no platform: .platform missing or null, or
# neither os nor architecture set. A component is unset when it is missing, null or "" (Go's
# encoding/json writes an unset field as ""); an unset variant means no variant.
# Errors (fail-closed, naming the index side): a platform that is not an object, only one of os and
# architecture set, or a set component that fails component_problem (e.g. a non-string variant).
def entry_platform($i):
  def unset: . == null or . == "";
  def bad($why): error("has an invalid index platform at manifests[\($i)]: \($why)");
  if . == null then empty
  elif type != "object" then bad("platform \(tojson) is not an object")
  elif (.os | unset) and (.architecture | unset) then empty
  else
    . as $pf
    | [ ("os", "architecture", "variant") as $k
        | $pf[$k]
        | if unset then
            (if $k == "variant" then empty
             else bad("\($k) is missing or empty (platform \($pf | tojson))") end)
          else
            component_problem as $why
            | if $why == null then . else bad("\($k) \(tojson) \($why)") end
          end ]
    | join("/")
  end;

# index_platforms: manifest JSON -> sorted, unique runnable platforms of an image index, each
# "os/arch[/variant]" exactly as the index spells it (variant only when set). Attestation entries
# and platform-less entries (see entry_platform) are left out.
# Errors (fail-closed): not an index or an empty one; an entry that is not an object; a malformed
# platform (see entry_platform); no runnable entry left.
def index_platforms:
  if type == "object" and (.manifests | type) == "array" and (.manifests | length) > 0 then
    [ range(0; .manifests | length) as $i
      | .manifests[$i]
      | if type == "object" then .
        else error("has an invalid index entry at manifests[\($i)]: \(tojson) is not an object") end
      | select(is_attestation | not)
      | .platform
      | entry_platform($i) ]
    | unique
    | if length == 0
      then error("lists no runnable platforms (only attestation or unknown entries)")
      else . end
  else error("is not a non-empty image index") end;
