#!/usr/bin/env bash
# Build the source-only server bundle: dist/spirebreak-server.tar.gz
#
# The bundle is imported on the target machine (Godot --import), so it deliberately
# carries no .godot/ cache. Web/Android/marketing artifacts are pruned to keep the
# upload small and the server tree clean.
#
# Usage:
#   tools/export_server.sh            # -> dist/spirebreak-server.tar.gz
#   OUT=/tmp/sb.tar.gz tools/export_server.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${DIST_DIR:-$ROOT/dist}"
OUT="${OUT:-$DIST_DIR/spirebreak-server.tar.gz}"
MAX_MB="${MAX_MB:-40}"
TMP="${OUT}.tmp.$$"

log() { printf '[export] %s\n' "$*"; }
die() { printf '[export] ERROR: %s\n' "$*" >&2; exit 1; }

command -v tar >/dev/null 2>&1 || die "tar not found"
command -v gzip >/dev/null 2>&1 || die "gzip not found"

[ -f "$ROOT/project.godot" ] || die "project.godot not found under $ROOT"
mkdir -p "$DIST_DIR"

log "repo: $ROOT"
log "output: $OUT"

# Keep this list in sync with docs/DEPLOY.md.
EXCLUDES=(
	--exclude=./.git
	--exclude=./.godot
	--exclude=./dist
	--exclude='./docs/index.*'
	--exclude='./preview-*.png*'
	--exclude='./shots-*'
	--exclude=./android
	--exclude=./icon-drafts
	--exclude='*.apk'
	--exclude='*.aab'
	--exclude='*.zip'
)

cleanup() { rm -f "$TMP" "${TMP}.list"; }
trap cleanup EXIT

log "sizes before pruning (key directories):"
du -sh "$ROOT/docs" "$ROOT/icon-drafts" "$ROOT/shots-v0.6" \
	"$ROOT/audio" "$ROOT/assets" "$ROOT/scripts" "$ROOT/data" 2>/dev/null | sort -h || true

# -n keeps gzip from embedding a timestamp/name, so repeated builds stay close
# to byte-identical. tar overwrites the destination atomically via rename below.
tar -C "$ROOT" \
	--sort=name \
	--owner=0 --group=0 --numeric-owner \
	"${EXCLUDES[@]}" \
	-cf - . | gzip -9n >"$TMP"

mv -f "$TMP" "$OUT"
chmod 0644 "$OUT"

size_bytes="$(stat -c '%s' "$OUT")"
size_mb="$((size_bytes / 1024 / 1024))"
limit_bytes="$((MAX_MB * 1024 * 1024))"

# Guard against accidental inclusion of the big generated artifacts.
if tar -tzf "$OUT" | grep -qE '^\./(\.godot|docs/index\.|shots-|icon-drafts/|android/|preview-)'; then
	die "bundle contains an excluded artifact"
fi
# Deploy assets must travel with the bundle: both units plus the directory env template.
tar -tzf "$OUT" >"${TMP}.list"
for asset in \
	deploy/spirebreak-server.service \
	deploy/spirebreak-directory.service \
	deploy/directory.env.example; do
	grep -qxF "./$asset" "${TMP}.list" || die "bundle is missing $asset"
done
rm -f "${TMP}.list"
log "deploy assets: server unit + directory unit + directory.env.example"
if [ "$size_bytes" -gt "$limit_bytes" ]; then
	die "bundle is ${size_mb}MB, over the ${MAX_MB}MB limit"
fi

log "files: $(tar -tzf "$OUT" | wc -l)"
log "uncompressed: $(gzip -l "$OUT" | awk 'NR==2 {printf "%.1fMB", $2/1024/1024}')"
log "compressed:   $(awk -v b="$size_bytes" 'BEGIN {printf "%.2fMB", b/1024/1024}') (limit ${MAX_MB}MB)"
log "largest entries:"
tar -tvzf "$OUT" | sort -k3 -n | tail -5 | awk '{printf "  %8.2fMB  %s\n", $3/1024/1024, $6}'
log "done"
