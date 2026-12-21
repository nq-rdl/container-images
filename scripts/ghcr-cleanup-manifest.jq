# The one strict reading of a registry manifest for the GHCR cleanup (issue #64), shared by
# scripts/ghcr-purge.sh (planning, and the post-delete verify) and scripts/ghcr-cleanup-select.jq,
# so the references planning keeps and the references verify checks are read the same way.
# Tested by tests/test-ghcr-cleanup.sh. Works on jq 1.6, 1.7 (CI) and 1.8 (pixi).
#
# A manifest is ONE JSON object. Its `manifests`, when present and not null, is a list of
# descriptors (objects), and its `subject`, when present and not null, is a descriptor; every
# child and subject descriptor has a sha256 digest (is_digest). Anything else is an error,
# never "no references": a reference skipped while reading would leave the version it names
# unreachable, so deletable.
#
# Use: jq -n -L scripts 'include "ghcr-cleanup-manifest"; read_manifest ...' <body file>
# (the selector includes it relative to its own file).

# is_digest: exactly "sha256:" and 64 lowercase hex digits. \A and \z, not ^ and $: jq's regex
# `$` also matches before a final newline, so "sha256:<64 hex>\n" would pass as a digest.
def is_digest: type == "string" and test("\\Asha256:[0-9a-f]{64}\\z");

def manifest_digest:
  if is_digest then . else error("reference \(tojson) is not a digest") end;

# manifest_children: the digest of each of a manifest's .manifests[] (an index's children).
def manifest_children:
  if .manifests == null then empty
  elif (.manifests | type) != "array" then error("manifests is a JSON \(.manifests | type), not a list")
  else .manifests[] | if type == "object" then .digest | manifest_digest else error("child \(tojson) is not a descriptor") end
  end;

# manifest_subject: the digest of a manifest's .subject (a referrer's subject), if it has one.
def manifest_subject:
  if .subject == null then empty
  elif (.subject | type) != "object" then error("subject is a JSON \(.subject | type), not a descriptor")
  else .subject.digest | manifest_digest
  end;

# manifest_refs: every digest a manifest references (its children, then its subject).
def manifest_refs: manifest_children, manifest_subject;

# read_manifest (with jq -n; the body is the input): the body's manifest, once it is exactly
# one JSON object whose references can all be read; an error otherwise.
def read_manifest:
  [inputs]
  | if length != 1 then error("not one JSON document (\(length))") else .[0] end
  | if type != "object" then error("a JSON \(type), not a manifest") else . end
  | . as $m | [manifest_refs] | $m;
