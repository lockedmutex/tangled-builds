#!/usr/bin/env bash
set -euo pipefail

# Prepares release checksums/notes (subcommand: prepare) and publishes the
# GitHub Release without overwriting existing releases (subcommand: publish).

DIST_DIR="${DIST_DIR:-dist}"
RELEASE_TAG="${RELEASE_TAG:?RELEASE_TAG is required}"
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:?UPSTREAM_COMMIT is required}"
EXPECTED_COUNT="${EXPECTED_COUNT:-5}"
TAG_REGEX='^knot-v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() {
  printf '%s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

validate_inputs() {
  if [[ ! "$RELEASE_TAG" =~ $TAG_REGEX ]]; then
    die "Invalid RELEASE_TAG: '${RELEASE_TAG}'"
  fi
  if [[ ! "$UPSTREAM_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
    die "Invalid UPSTREAM_COMMIT: '${UPSTREAM_COMMIT}'"
  fi
  if [[ -z "${GITHUB_REPOSITORY:-}" ]]; then
    die "GITHUB_REPOSITORY is required"
  fi
}

ensure_release_not_published() {
  local response err_file draft
  err_file="$(mktemp)"
  if response="$(gh api "repos/${GITHUB_REPOSITORY}/releases/tags/${RELEASE_TAG}" 2>"$err_file")"; then
    rm -f "$err_file"
    draft="$(printf '%s' "$response" | jq -r '.draft // false')"
    if [[ "$draft" == "false" ]]; then
      die "Refusing to overwrite already-published GitHub Release '${RELEASE_TAG}'"
    fi
    die "A draft release already exists for '${RELEASE_TAG}'; delete or publish it manually before retrying"
  fi

  local err_msg
  err_msg="$(cat "$err_file")"
  rm -f "$err_file"
  if [[ "$err_msg" == *"404"* || "$err_msg" == *"Not Found"* ]]; then
    return 0
  fi
  die "Failed to check existing releases for '${RELEASE_TAG}': ${err_msg}"
}

collect_archives() {
  find "$DIST_DIR" -maxdepth 1 -type f -name 'knot-server-*.tar.gz' -printf '%f\n' | LC_ALL=C sort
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

prepare_release() {
  local archives=() version is_prerelease="false" archive_count missing_count

  validate_inputs
  ensure_release_not_published

  mapfile -t archives < <(collect_archives)
  archive_count="${#archives[@]}"
  if [[ "$archive_count" -eq 0 ]]; then
    die "No compiled release archives found in '${DIST_DIR}'; refusing to publish an empty release"
  fi

  log "Generating SHA256SUMS for ${archive_count} archive(s)"
  (
    cd "$DIST_DIR"
    sha256sum "${archives[@]}" >SHA256SUMS
  )

  DIST_DIR="$DIST_DIR" \
  RELEASE_TAG="$RELEASE_TAG" \
  UPSTREAM_COMMIT="$UPSTREAM_COMMIT" \
  GITHUB_REPOSITORY="$GITHUB_REPOSITORY" \
  OUT_FILE="${DIST_DIR}/RELEASE_NOTES.md" \
    bash "${SCRIPT_DIR}/render-release-notes.sh"

  version="${RELEASE_TAG#knot-}"
  if [[ "$version" == *-* ]]; then
    is_prerelease="true"
  fi

  missing_count=$((EXPECTED_COUNT - archive_count))
  if [[ "$missing_count" -lt 0 ]]; then
    missing_count=0
  fi

  write_output "is_prerelease" "$is_prerelease"
  write_output "archive_count" "$archive_count"
  write_output "missing_count" "$missing_count"

  if [[ "$missing_count" -gt 0 ]]; then
    log "::warning::Partial release prepared for ${RELEASE_TAG}: ${archive_count}/${EXPECTED_COUNT} targets built"
  fi
}

publish_release() {
  local archives=() assets=() version is_prerelease="false" title args=()

  validate_inputs
  ensure_release_not_published

  mapfile -t archives < <(collect_archives)
  if [[ "${#archives[@]}" -eq 0 ]]; then
    die "No release archives found in '${DIST_DIR}'"
  fi
  if [[ ! -s "${DIST_DIR}/SHA256SUMS" ]]; then
    die "Missing ${DIST_DIR}/SHA256SUMS; run prepare first"
  fi
  if [[ ! -s "${DIST_DIR}/RELEASE_NOTES.md" ]]; then
    die "Missing ${DIST_DIR}/RELEASE_NOTES.md; run prepare first"
  fi

  local name
  for name in "${archives[@]}"; do
    assets+=("${DIST_DIR}/${name}")
  done
  assets+=("${DIST_DIR}/SHA256SUMS")

  version="${RELEASE_TAG#knot-}"
  title="Knot ${version} (Unofficial Builds)"
  args=(
    release create "$RELEASE_TAG"
    "${assets[@]}"
    --title "$title"
    --notes-file "${DIST_DIR}/RELEASE_NOTES.md"
  )
  if [[ "$version" == *-* ]]; then
    is_prerelease="true"
    args+=(--prerelease)
  fi

  log "Publishing GitHub Release '${RELEASE_TAG}' (prerelease=${is_prerelease}, assets=${#assets[@]})"
  gh "${args[@]}"

  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      printf '## Published %s (%s/%s targets)\n\n' "$RELEASE_TAG" "${#archives[@]}" "$EXPECTED_COUNT"
      cat "${DIST_DIR}/RELEASE_NOTES.md"
    } >>"$GITHUB_STEP_SUMMARY"
  fi
}

main() {
  local cmd="${1:-prepare}"
  case "$cmd" in
    prepare) prepare_release ;;
    publish) publish_release ;;
    *) die "Usage: $0 [prepare|publish]" ;;
  esac
}

main "$@"
