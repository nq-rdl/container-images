# Platform handling (image index and image.yaml) for the base-pin checks: the jq implementation
# behind scripts/lib/platforms.sh. The index and platform logic is used by all of them
# (tests/test-chained-bases-reachable.sh, scripts/repin-chained-base.sh, the FROM-pin step in
# .github/workflows/validate-base-pins.yml and .github/workflows/base-drift.yml);
# platforms_from_json, the image.yaml reader for yq's JSON, only by the two workflows, which have
# yq. The guard and the repin script read image.yaml with declared_platforms (awk, in
# platforms.sh) instead.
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

# show: any value -> its JSON text with every code point outside printable ASCII written as a
# \uXXXX escape (a surrogate pair above U+FFFF). tojson leaves non-ASCII as is, so a U+0085 or
# U+00A0 in a reason would be invisible in a log. No regex builtins: code points and arithmetic.
def show:
  def u4($n): "\\u" + ([4096, 256, 16, 1] | map(($n / . | floor) % 16 | "0123456789abcdef"[.:. + 1]) | add);
  [ tojson | explode[]
    | if . >= 32 and . < 127 then [.] | implode
      elif . < 65536 then u4(.)
      else (. - 65536) as $c | u4(55296 + ($c / 1024 | floor)) + u4(56320 + $c % 1024) end ]
  | add;

# component_problem($k): platform component $k ("os", "architecture" or "variant") -> null when it
# is one containerd's platform specifier parser accepts, else what is wrong with it. That is
# Parse in containerd/platforms platforms.go (v1.0.0-rc.5, and main at 848e010 as of 2026-12-21):
# every part after the os must match specifierRe ^[A-Za-z0-9_.-]+$ (main also rejects "." and
# ".."), the os part osRe, whose name has no "." ([A-Za-z0-9_-]+; the "(os.version)" suffix osRe
# also allows is not taken here). Checked on the code points as given, before canonical
# normalizes anything, on both sides (image.yaml and the index), so whitespace, controls, "/",
# "$", U+0085 or U+00A0 can neither pass here while the build's parser rejects them nor make one
# component read as another platform or part of the "/"-joined, space-separated strings
# platforms travel as. Code points, not regex.
def component_problem($k):
  def allowed:
    (. >= 65 and . <= 90) or (. >= 97 and . <= 122) or (. >= 48 and . <= 57)
    or . == 95 or . == 45 or (. == 46 and $k != "os");
  if type != "string" then "is not a string"
  elif . == "" then "is empty"
  elif any(explode[]; . <= 32 or . == 127) then "contains whitespace or a control character"
  elif any(explode[]; . == 47) then "contains \"/\""
  elif any(explode[]; allowed | not) then
    "contains a character outside " + (if $k == "os" then "[A-Za-z0-9_-]" else "[A-Za-z0-9_.-]" end)
  elif . == "." or . == ".." then "must not be \".\" or \"..\""
  else null end;

# canonical_platform($side): "os/arch[/variant]" string -> canonical form. Errors on anything
# else (not two or three "/"-separated parts, or a part that fails component_problem), naming
# $side ("wanted" for a platform from image.yaml, "index" for one from the registry's index) so
# the caller's message blames the right source. Values are shown with show, so a tab, newline or
# non-ASCII character in them is visible.
def canonical_platform($side):
  . as $s
  | split("/") as $p
  | def bad($why): error("invalid \($side) platform \($s | show): \($why)");
    if ($p | length) < 2 or ($p | length) > 3 then bad("want os/arch[/variant]")
    else
      [ range(0; $p | length) as $i
        | ["os", "architecture", "variant"][$i] as $k
        | $p[$i]
        | component_problem($k) as $why
        | if $why == null then empty else bad("\($k) \(show) \($why)") end ]
      | {os: $p[0], architecture: $p[1], variant: ($p[2] // "")} | canonical
    end;

# platforms_from_json: an image.yaml document as `yq -o=json` prints it -> its platforms, each
# exactly as written, in order: .platforms, or ["linux/amd64"] when the document or .platforms is
# null (no image.yaml content, no platforms key, or `platforms:` with no value), the default every
# base-pin check uses. One YAML value is one platform: callers pass the values on one per line, so
# a value with a line break (a multi-line block or quoted scalar) would read as several platforms
# and an empty one could vanish; both are refused here. The values are not otherwise validated:
# canonical_platform does that (missing_platforms / canonical_platforms).
# Errors (fail-closed, worded to follow the image.yaml path): a document that is not a mapping,
# .platforms that is not a list or is an empty one, an item that is not a string, is empty or
# contains a line feed or carriage return.
def platforms_from_json:
  if . == null then ["linux/amd64"]
  elif type != "object" then error("is not a YAML mapping")
  else
    .platforms
    | if . == null then ["linux/amd64"]
      elif type != "array" then error("has an invalid platforms value: \(show) is not a list")
      elif length == 0 then error("has an invalid platforms value: [] is an empty list")
      else
        . as $l
        | [ range(0; $l | length) as $i
            | $l[$i]
            | def bad($why):
                error("has an invalid platforms item at platforms[\($i)]: \(show) \($why)");
              if type != "string" then bad("is not a string")
              elif . == "" then bad("is empty")
              elif any(explode[]; . == 10 or . == 13) then
                bad("contains a line break (one YAML value is one platform; write one"
                    + " \"- os/arch[/variant]\" item per platform)")
              else . end ]
      end
  end;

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
# architecture set, or a set component that fails component_problem (e.g. a non-string variant,
# a U+00A0 in os).
def entry_platform($i):
  def unset: . == null or . == "";
  def bad($why): error("has an invalid index platform at manifests[\($i)]: \($why)");
  if . == null then empty
  elif type != "object" then bad("platform \(show) is not an object")
  elif (.os | unset) and (.architecture | unset) then empty
  else
    . as $pf
    | [ ("os", "architecture", "variant") as $k
        | $pf[$k]
        | if unset then
            (if $k == "variant" then empty
             else bad("\($k) is missing or empty (platform \($pf | show))") end)
          else
            component_problem($k) as $why
            | if $why == null then . else bad("\($k) \(show) \($why)") end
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
        else error("has an invalid index entry at manifests[\($i)]: \(show) is not an object") end
      | select(is_attestation | not)
      | .platform
      | entry_platform($i) ]
    | unique
    | if length == 0
      then error("lists no runnable platforms (only attestation or unknown entries)")
      else . end
  else error("is not a non-empty image index") end;
