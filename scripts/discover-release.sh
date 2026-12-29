#!/usr/bin/env bash
set -euo pipefail

# Discovers the latest upstream Tangled Knot release tag (or validates a manual
# tag input), skips already-published GitHub Releases unless force_rebuild is
# enabled, and resolves the exact commit SHA before any builds begin.

UPSTREAM_REPO="${UPSTREAM_REPO:-https://tangled.org/tangled.org/core}"
MANUAL_TAG="${MANUAL_TAG:-}"
INCLUDE_PRERELEASES="${INCLUDE_PRERELEASES:-false}"
FORCE_REBUILD="${FORCE_REBUILD:-false}"
TAG_REGEX='^knot-v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'

log() {
  printf '%s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

validate_tag_format() {
  local tag="$1"
  if [[ ! "$tag" =~ $TAG_REGEX ]]; then
    die "Invalid Knot tag format: '$tag' (expected knot-vX.Y.Z or knot-vX.Y.Z-prerelease)"
  fi
}

validate_commit_sha() {
  local sha="$1"
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    die "Invalid commit SHA resolved from upstream: '$sha'"
  fi
}

list_upstream_tags() {
  git ls-remote --tags "$UPSTREAM_REPO" 'refs/tags/knot-v*'
}

select_latest_tag() {
  local refs_file="$1"
  local include_pre="$2"

  python3 - "$include_pre" "$refs_file" <<'PY'
import re
import sys

include_pre = sys.argv[1].lower() == "true"
refs_file = sys.argv[2]

pattern = re.compile(
    r"^knot-v(?P<major>0|[1-9][0-9]*)\.(?P<minor>0|[1-9][0-9]*)\.(?P<patch>0|[1-9][0-9]*)"
    r"(?:-(?P<pre>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)

def semver_sort_key(item):
    major, minor, patch, pre, _tag = item
    if pre is None:
        # Stable release sorts after any prerelease of the same X.Y.Z.
        return (major, minor, patch, 1, ())
    parts = []
    for ident in pre.split("."):
        if ident.isdigit():
            # Numeric identifiers have lower precedence than non-numeric.
            parts.append((0, int(ident), ""))
        else:
            parts.append((1, 0, ident))
    return (major, minor, patch, 0, tuple(parts))

candidates = {}
with open(refs_file, "r", encoding="utf-8") as handle:
    for line in handle:
        parts = line.strip().split()
        if len(parts) != 2:
            continue
        ref = parts[1]
        if ref.endswith("^{}"):
            ref = ref[:-3]
        if not ref.startswith("refs/tags/"):
            continue
        tag = ref[len("refs/tags/"):]
        match = pattern.match(tag)
        if not match:
            continue
        pre = match.group("pre")
        if pre is not None and not include_pre:
            continue
        candidates[tag] = (
            int(match.group("major")),
            int(match.group("minor")),
            int(match.group("patch")),
            pre,
            tag,
        )

if not candidates:
    sys.exit(0)

best = max(candidates.values(), key=semver_sort_key)
print(best[4])
PY
}

resolve_tag_commit() {
  local tag="$1"
  local refs direct peeled

  refs="$(git ls-remote --tags "$UPSTREAM_REPO" "refs/tags/${tag}" "refs/tags/${tag}^{}")"
  if [[ -z "$refs" ]]; then
    die "Upstream tag '${tag}' was not found in ${UPSTREAM_REPO}"
  fi

  peeled="$(printf '%s\n' "$refs" | awk -v ref="refs/tags/${tag}^{}" '$2 == ref { print $1; exit }')"
  direct="$(printf '%s\n' "$refs" | awk -v ref="refs/tags/${tag}" '$2 == ref { print $1; exit }')"

  if [[ -n "$peeled" ]]; then
    printf '%s\n' "$peeled"
  elif [[ -n "$direct" ]]; then
    printf '%s\n' "$direct"
  else
    die "Failed to parse commit SHA for tag '${tag}'"
  fi
}

is_release_published() {
  local tag="$1"
  local repo="${GITHUB_REPOSITORY:-}"
  local response err_file http_status draft

  if [[ -z "$repo" ]]; then
    log "GITHUB_REPOSITORY is not set; skipping published-release check"
    return 1
  fi

  err_file="$(mktemp)"
  if response="$(gh api "repos/${repo}/releases/tags/${tag}" 2>"$err_file")"; then
    rm -f "$err_file"
    draft="$(printf '%s' "$response" | jq -r '.draft // false')"
    if [[ "$draft" == "false" ]]; then
      return 0
    fi
    return 1
  fi

  http_status="$(cat "$err_file")"
  rm -f "$err_file"
  if [[ "$http_status" == *"404"* || "$http_status" == *"Not Found"* ]]; then
    return 1
  fi
  die "Failed to query GitHub Release status for '${tag}': ${http_status}"
}

write_output() {
  local key="$1"
  local value="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$key" "$value" >>"$GITHUB_OUTPUT"
  else
    printf '%s=%s\n' "$key" "$value"
  fi
}

main() {
  local selected_tag="" commit_sha="" version="" is_prerelease="false" should_build="true"

  if [[ -n "$MANUAL_TAG" ]]; then
    validate_tag_format "$MANUAL_TAG"
    selected_tag="$MANUAL_TAG"
    log "Using manually specified tag: ${selected_tag}"
  else
    local refs_file
    refs_file="$(mktemp)"
    log "Fetching Knot tags from ${UPSTREAM_REPO}"
    list_upstream_tags >"$refs_file"
    selected_tag="$(select_latest_tag "$refs_file" "$INCLUDE_PRERELEASES")"
    rm -f "$refs_file"
    if [[ -z "$selected_tag" ]]; then
      log "No matching Knot release tags found"
      write_output "should_build" "false"
      return 0
    fi
    validate_tag_format "$selected_tag"
    log "Latest matching upstream tag: ${selected_tag}"
  fi

  version="${selected_tag#knot-}"
  if [[ "$version" == *-* ]]; then
    is_prerelease="true"
  fi

  if [[ "$FORCE_REBUILD" != "true" ]] && is_release_published "$selected_tag"; then
    log "Release '${selected_tag}' is already published; skipping build"
    should_build="false"
  else
    commit_sha="$(resolve_tag_commit "$selected_tag")"
    validate_commit_sha "$commit_sha"
    log "Resolved ${selected_tag} -> ${commit_sha}"
  fi

  write_output "should_build" "$should_build"
  write_output "tag" "$selected_tag"
  write_output "version" "$version"
  write_output "commit" "$commit_sha"
  write_output "is_prerelease" "$is_prerelease"
}

main "$@"
