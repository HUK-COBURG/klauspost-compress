#!/usr/bin/env bash
# Erzeugt für jedes neue Upstream-Release vX.Y.Z von klauspost/compress ein Tag
# vX.Y.Z-without-testdata: ein Commit direkt auf dem Upstream-Tag, in dem alle
# testdata-Ordner sowie .github (Upstream-Workflows) entfernt sind
#
# Es werden nur Versionen erzeugt, die neuer als das neueste vorhandene
# *-without-testdata-Tag sind (kein Backfill älterer Versionen).
#
# Umgebungsvariablen:
#   DRY_RUN=true   Tags nur lokal erzeugen und prüfen, nicht pushen (danach wieder löschen)
#   PUSH_REMOTE    Remote für Fork-Tags (Default: origin)
#   UPSTREAM_URL   Upstream-Repository (Default: https://github.com/klauspost/compress.git)
set -euo pipefail

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/klauspost/compress.git}"
PUSH_REMOTE="${PUSH_REMOTE:-origin}"
DRY_RUN="${DRY_RUN:-false}"
SUFFIX="-without-testdata"
COMMIT_MSG="removed testdata"
BOT_NAME="${BOT_NAME:-klauspost-sync-bot}"
BOT_EMAIL="${BOT_EMAIL:-klauspost-sync-bot@users.noreply.github.com}"

log() { echo "[sync] $*"; }

# version_gt A B: true, wenn A > B (Versionssortierung)
version_gt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]
}

WORKDIR="$(mktemp -d)"
CREATED=()
cleanup() {
  git worktree remove --force "$WORKDIR/wt" >/dev/null 2>&1 || true
  rm -rf "$WORKDIR"
  if [ "$DRY_RUN" = "true" ] && [ "${#CREATED[@]}" -gt 0 ]; then
    git tag -d "${CREATED[@]}" >/dev/null
    log "DRY_RUN: lokale Tags wieder entfernt"
  fi
}
trap cleanup EXIT

if ! git remote get-url upstream >/dev/null 2>&1; then
  git remote add upstream "$UPSTREAM_URL"
fi
log "Hole Tags von $PUSH_REMOTE und upstream"
git fetch --quiet --tags "$PUSH_REMOTE"
git fetch --quiet --tags upstream

# Neueste bereits vorhandene Fork-Version (ohne Suffix)
LATEST="$(git ls-remote --tags --refs "$PUSH_REMOTE" "v*${SUFFIX}" \
  | sed -E "s#.*refs/tags/(.*)${SUFFIX}\$#\1#" | sort -V | tail -n1)"
if [ -z "$LATEST" ]; then
  echo "::error::Kein vorhandenes *${SUFFIX}-Tag auf $PUSH_REMOTE gefunden" >&2
  exit 1
fi
log "Neueste Fork-Version: ${LATEST}${SUFFIX}"

# Nur finale Releases vX.Y.Z (keine -rc o.ä.), neuer als LATEST
CANDIDATES=()
while IFS= read -r tag; do
  if version_gt "$tag" "$LATEST"; then CANDIDATES+=("$tag"); fi
done < <(git ls-remote --tags --refs upstream 'v*' \
  | sed -E 's#.*refs/tags/##' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V)

if [ "${#CANDIDATES[@]}" -eq 0 ]; then
  log "Keine neuen Upstream-Releases"
  exit 0
fi
log "Neue Upstream-Releases: ${CANDIDATES[*]}"

for TAG in "${CANDIDATES[@]}"; do
  NEW="${TAG}${SUFFIX}"
  if git ls-remote --exit-code --tags --refs "$PUSH_REMOTE" "refs/tags/$NEW" >/dev/null; then
    log "$NEW existiert bereits, übersprungen"
    continue
  fi
  log "Erzeuge $NEW"

  git worktree add --quiet --detach "$WORKDIR/wt" "refs/tags/$TAG^{commit}"
  (
    cd "$WORKDIR/wt"
    # Alle versionierten Dateien in testdata-Ordnern (beliebige Tiefe) entfernen
    git rm -r -q --ignore-unmatch -- ':(glob)**/testdata/**'
    # Upstream-Workflows/Dependabot-Config entfernen: Bei einem Tag-Push liest GitHub die
    # Workflows aus dem getaggten Commit (z. B. release.yml -> goreleaser im Fork).
    git rm -r -q --ignore-unmatch -- .github
    if git ls-files | grep -Eq '(^|/)testdata/|^\.github/'; then
      echo "::error::$NEW enthält noch testdata- oder .github-Dateien" >&2
      exit 1
    fi

    # Sanity-Check: Modul muss ohne testdata bauen (z. B. kein go:embed auf testdata)
    if command -v go >/dev/null 2>&1; then
      log "go build ./... für $NEW"
      go build ./...
    else
      log "go nicht gefunden, Build-Check übersprungen"
    fi

    git -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" \
      commit -q --allow-empty -m "$COMMIT_MSG"
    git tag "$NEW"
  )
  git worktree remove --force "$WORKDIR/wt"
  CREATED+=("$NEW")

  if [ "$DRY_RUN" = "true" ]; then
    log "DRY_RUN: $NEW nicht gepusht ($(git rev-parse --short "$NEW"))"
  else
    git push --quiet "$PUSH_REMOTE" "refs/tags/$NEW"
    log "$NEW gepusht"
  fi
done
