# Pure GHCR cleanup selector for ONE package: no I/O, same input -> same plan.
# Called by scripts/ghcr-purge.sh; tested by tests/test-ghcr-cleanup.sh. Reads every manifest
# with scripts/ghcr-cleanup-manifest.jq (included from this file's directory), the same strict
# reading as the caller's planning and post-delete verify.
#
# Input (one JSON object):
#   package          package name (messages only)
#   versions         GitHub Packages API version list, all pages:
#                    [{id, name: "sha256:<64hex>", created_at, updated_at, metadata.container.tags}]
#   tag_digests      {"<tag>": "sha256:..."} for EVERY registry tag (crane ls + crane digest)
#   pins             ["sha256:..."] digests of this package pinned in the repo
#   absent_pins      ["sha256:..."] pins missing from the listing that the registry does not have
#                    either (the caller asked it: MANIFEST_UNKNOWN / 404); optional, default []
#   manifests        {"sha256:...": <manifest JSON> | null}, one per listed version (null = fetch failed)
#   now              epoch seconds
#   min_age_days     untagged versions active more recently than this are kept
#   keep_superseded  also keep the newest N superseded builds no other rule keeps
#   max_delete       circuit breaker
#
# A version is deleted only if nothing can reach it. Retention roots:
#   tagged                 tagged in the API listing, or the digest of any registry tag
#   pinned                 a repo pin present in the listing (a pin in absent_pins is only a note)
#   younger-than-min-age   untagged, newest of created_at/updated_at within min_age_days (if
#                          either timestamp is missing or unparseable, the version counts as young)
#   superseded             the newest keep_superseded orphan roots left over: untagged versions
#                          no listed manifest references and that are not referrers
# Closure (fixpoint): every .manifests[].digest of a kept index (child-of-kept), the
# .subject.digest of every kept manifest (subject-of-kept: a kept referrer keeps its subject and,
# through it, the subject's children), and every version whose .subject.digest is kept
# (referrer-of-kept), recursively.
#
# Fail-closed: status "abort" (delete nothing in this package) when
#   - the input is malformed (bad version entry, duplicate digest, a tag target or repo pin that
#     is not a digest, bad number). A digest is exactly "sha256:" and 64 hex digits
#     (ghcr-cleanup-manifest.jq's is_digest);
#   - a registry tag points at a digest missing from the listing (a push raced the listing);
#   - a repo pin is missing from the listing and not in absent_pins: the registry may still
#     serve it, so the listing is incomplete and the pinned image's children could be in it
#     without the pin to keep them;
#   - any listed manifest could not be fetched (its references are unknown, so nothing can be
#     proven unreachable, and keeping it while deleting its possible children could break it);
#   - any listed manifest cannot be read (ghcr-cleanup-manifest.jq: a manifests that is not a
#     list of descriptors, a subject that is not a descriptor, a child or subject without a
#     sha256 digest): a reference skipped there could be a kept index's child;
#   - a kept manifest references a digest missing from the listing (an index child, or a kept
#     referrer's subject);
#   - the delete set would contain a tagged or pinned version (cannot happen; asserted anyway);
#   - the delete set is larger than max_delete.
#
# Output: {package, status: "ok"|"abort", reason, notes,
#          keep:   [{id, digest, why, tags}]                                   (by id)
#          delete: [{id, digest, created_at, updated_at, parents}]}           (parents first)
# Delete order: a version comes after every delete-set version that references it (index ->
# child, referrer -> subject), so an interrupted run never leaves a kept index without a child.
# `parents` lists those referencing versions; the caller skips a version whose parent's DELETE
# failed.
# Works on jq 1.6, 1.7 (CI) and 1.8 (pixi).

include "ghcr-cleanup-manifest" {search: "./"};

def epoch_or_null: try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null;
# Newest of created_at / updated_at, in epoch seconds; null (counted as young, so kept) if
# EITHER is missing or unparseable. Falling back to the readable one could call a version old
# that was updated recently.
def last_active:
  [ .created_at, .updated_at | if type == "string" then epoch_or_null else null end ]
  | if any(. == null) then null else max end;
def api_tags: (.metadata.container.tags // []) | map(select(type == "string"));
def set: map({key: ., value: true}) | from_entries;
# Child digests of the manifest of digest `.` (an index's .manifests[].digest), and its
# .subject.digest or null. Strict (ghcr-cleanup-manifest.jq): the input is checked first (the
# "cannot read manifest(s)" abort), so these never meet a manifest they cannot read.
def children($m): [ ($m[.] // {}) | manifest_children ];
def subject_of($m): [ ($m[.] // {}) | manifest_subject ] | .[0];

# Fixpoint closure of a keep map {digest: why}: forward over index children and the .subject of
# every kept manifest (a kept referrer is useless without its subject), backward over referrers
# of kept manifests. Each round adds what the current keep set reaches; it stops when a round
# adds nothing, so a kept referrer's subject's children, a referrer of a subject kept that way,
# and so on, are all kept.
def close($m; $names):
  . as $k
  | ([ $k | keys[] | children($m)[] | select($k[.] == null) ] | unique) as $kids
  | ([ $k | keys[] | subject_of($m) | select(. != null and $k[.] == null) ] | unique) as $subjects
  | ([ $names[] | select($k[.] == null) | select((subject_of($m) // "") as $s | $k[$s] != null) ]) as $refs
  | if ($kids | length) + ($subjects | length) + ($refs | length) == 0 then $k
    else ($k + ($refs | map({key: ., value: "referrer-of-kept"}) | from_entries)
             + ($subjects | map({key: ., value: "subject-of-kept"}) | from_entries)
             + ($kids | map({key: ., value: "child-of-kept"}) | from_entries))
         | close($m; $names)
    end;

# Longest-path depth inside the delete set; null if it does not settle (a cycle: impossible
# for content-addressed manifests, but never loop forever on bad input).
def depths($parents; $budget):
  . as $d
  | ($d | with_entries(.value = ([ ($parents[.key] // [])[] | $d[.] + 1 ] + [0] | max))) as $n
  | if $n == $d then $d elif $budget <= 0 then null else ($n | depths($parents; $budget - 1)) end;

def abort($reason): {package: .package, status: "abort", reason: $reason, notes: [], keep: [], delete: []};
def nonneg_int: type == "number" and . >= 0 and . == floor;

. as $in
| ($in.versions // null) as $vs
| ($in.manifests // {}) as $m
| ($in.tag_digests // {}) as $td
| if ($vs | type) != "array" then $in | abort("versions is not an array")
  elif ([ $vs[] | select((type != "object") or ((.id | type) != "number") or ((.name | is_digest) | not)) ] | length) > 0
    then $in | abort("malformed version entries (need numeric id and sha256 name)")
  elif ($vs | map(.name) | unique | length) != ($vs | length) then $in | abort("duplicate digests in the versions listing")
  elif ($td | type) != "object" or ([ $td[] | select(is_digest | not) ] | length) > 0 then $in | abort("malformed tag_digests")
  elif (($in.pins // []) | if type == "array" then any(.[]; is_digest | not) else true end)
    then $in | abort("malformed pins (need a list of sha256 digests)")
  elif ($m | type) != "object" then $in | abort("malformed manifests")
  elif ([ $in.now, $in.min_age_days, $in.keep_superseded, $in.max_delete ] | all(nonneg_int) | not)
    then $in | abort("now, min_age_days, keep_superseded and max_delete must be non-negative integers")
  else
    ($vs | map(.name)) as $names
  | ($names | set) as $listed
  | ($vs | map({key: .name, value: .}) | from_entries) as $byd
  | ([ $td | to_entries[] | select($listed[.value] == null) | "\(.key)=\(.value)" ]) as $unlisted
  | ([ $names[] | select(($m[.] | type) != "object") ]) as $unfetched
  | ([ $names[] | . as $d | $m[$d] | select(type == "object")
       | try ([manifest_refs] | empty) catch "\($d) (\(.))" ]) as $unreadable
  | ([ ($in.pins // [])[] | select(is_digest) ] | unique) as $pins
  | ([ ($in.absent_pins // [])[]? | select(is_digest) ] | set) as $absent
  | ([ $pins[] | select($listed[.] == null) | select($absent[.] == null) ]) as $unlisted_pins
  | if ($unlisted | length) > 0 then
      $in | abort("registry tag digest(s) not in the versions listing (race?): \($unlisted | join(", "))")
    elif ($unlisted_pins | length) > 0 then
      $in | abort("repo pin(s) not in the versions listing and not shown absent from the registry (an incomplete listing?): \($unlisted_pins | join(", "))")
    elif ($unfetched | length) > 0 then
      $in | abort("cannot fetch manifest(s): \($unfetched | join(", "))")
    elif ($unreadable | length) > 0 then
      $in | abort("cannot read manifest(s): \($unreadable | join(", "))")
    else
      ([ $vs[] | select((api_tags | length) > 0) | .name ] + [ $td[] ] | unique) as $tagged
    | ($in.now - $in.min_age_days * 86400) as $cutoff
    | ([ $vs[] | select((api_tags | length) == 0)
         | select(last_active as $t | $t == null or $t > $cutoff) | .name ]) as $young
    | (  ($young | map({key: ., value: "younger-than-min-age"}) | from_entries)
       + ([ $pins[] | select($listed[.] != null) ] | map({key: ., value: "pinned"}) | from_entries)
       + ($tagged | map({key: ., value: "tagged"}) | from_entries)
      ) as $roots
    | ($roots | close($m; $names)) as $keep1
    # Superseded builds: orphan roots (no listed manifest references them, not a referrer).
    | ([ $names[] | children($m)[] ] | set) as $referenced
    | ([ $vs[] | select($keep1[.name] == null) | select($referenced[.name] == null)
         | select((.name | subject_of($m)) == null) ]
       | sort_by([(last_active // 0), .id]) | reverse | .[0:$in.keep_superseded] | map(.name)) as $sup
    | ($keep1 + ($sup | map({key: ., value: "superseded"}) | from_entries) | close($m; $names)) as $keep
    | ([ $keep | keys[] | select($listed[.] == null) ]) as $dangling
    | if ($dangling | length) > 0 then
        $in | abort("kept manifest(s) reference digest(s) not in the versions listing: \($dangling | join(", "))")
      else
        ([ $vs[] | select($keep[.name] == null) ]) as $del
      | ($del | map(.name) | set) as $dset
      | ([ $del[] | .name as $u
           | ( ($u | children($m))[], ($u | subject_of($m) // empty) )
           | select($dset[.] != null) | {child: ., parent: $u} ]
         | group_by(.child) | map({key: .[0].child, value: (map(.parent) | unique)}) | from_entries) as $parents
      | ($del | map({key: .name, value: 0}) | from_entries | depths($parents; ($del | length) + 1)) as $depth
      | ($tagged + $pins | set) as $protected
      | if $depth == null then $in | abort("reference cycle in the delete set")
        elif ([ $del[] | select($protected[.name] != null or (api_tags | length) > 0) ] | length) > 0 then
          $in | abort("BUG: a tagged or pinned version was selected for deletion")
        elif ($del | length) > $in.max_delete then
          $in | abort("circuit breaker: \($del | length) deletions > max-delete \($in.max_delete)")
        else
          { package: $in.package,
            status: "ok",
            reason: null,
            notes: [ $pins[] | select($listed[.] == null)
                     | "repo pin \(.) is not in the versions listing or the registry (nothing to keep)" ],
            keep: [ $vs[] | select($keep[.name] != null)
                    | .name as $n
                    | {id, digest: $n, why: $keep[$n],
                       tags: (api_tags + [ $td | to_entries[] | select(.value == $n) | .key ] | unique)} ]
                  | sort_by(.id),
            delete: [ $del
                      | sort_by([$depth[.name], ((.created_at | epoch_or_null) // 0), .id])[]
                      | {id, digest: .name, created_at, updated_at, parents: ($parents[.name] // [])} ] }
        end
      end
    end
  end
