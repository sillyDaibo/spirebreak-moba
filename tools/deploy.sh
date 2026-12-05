#!/usr/bin/env bash
# Deploy Spirebreak's headless Godot server to a remote Ubuntu host.
#
#   tools/deploy.sh                       # build + upload + import + (re)start
#   tools/deploy.sh --no-restart          # deploy without touching systemd
#   tools/deploy.sh --skip-godot          # reuse an existing /opt/godot/godot
#   tools/deploy.sh --smoke               # also run tools/sim_match.gd remotely
#   GODOT_ZIP=/path/to/Godot_v4.7.2-stable_linux.x86_64.zip tools/deploy.sh
#
# Everything it writes on the target lives under /opt/spirebreak and /opt/godot,
# plus /etc/systemd/system/spirebreak-{server,directory}.service and
# /etc/spirebreak/directory.env. It never touches other services, ports or
# firewall rules.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST="${HOST:-root@39.102.82.181}"
APP_DIR="${APP_DIR:-/opt/spirebreak}"
GODOT_DIR="${GODOT_DIR:-/opt/godot}"
GODOT_VERSION="${GODOT_VERSION:-4.7.2}"
SERVICE_NAME="${SERVICE_NAME:-spirebreak-server}"
SERVICE_FILE="$ROOT/deploy/$SERVICE_NAME.service"
DIR_SERVICE_NAME="${DIR_SERVICE_NAME:-spirebreak-directory}"
DIR_SERVICE_FILE="$ROOT/deploy/$DIR_SERVICE_NAME.service"
DIR_ENV_EXAMPLE="$ROOT/deploy/directory.env.example"
DIR_ENV_DIR="${DIR_ENV_DIR:-/etc/spirebreak}"
DIR_ENV_FILE="$DIR_ENV_DIR/directory.env"
DIR_PORT="${DIR_PORT:-8088}"
PORT="${PORT:-27015}"
BUNDLE="$ROOT/dist/spirebreak-server.tar.gz"
STAGE="$ROOT/dist/server-root"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/spirebreak"
ZIP_NAME="Godot_v${GODOT_VERSION}-stable_linux.x86_64.zip"
ZIP_URL="https://github.com/godotengine/godot/releases/download/${GODOT_VERSION}-stable/${ZIP_NAME}"
LOCAL_ZIP="${GODOT_ZIP:-$CACHE_DIR/$ZIP_NAME}"
REMOTE_ZIP="$GODOT_DIR/$ZIP_NAME"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
RSYNC_RSH=(ssh "${SSH_OPTS[@]}")

SKIP_GODOT=0
SKIP_IMPORT=0
DO_RESTART=1
FORCE_START=0
DO_SMOKE=0

log() { printf '[deploy] %s\n' "$*"; }
warn() { printf '[deploy] WARN: %s\n' "$*" >&2; }
die() { printf '[deploy] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
	sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
	case "$1" in
		--skip-godot) SKIP_GODOT=1 ;;
		--skip-import) SKIP_IMPORT=1 ;;
		--no-restart) DO_RESTART=0 ;;
		--force-start) FORCE_START=1 ;;
		--smoke) DO_SMOKE=1 ;;
		-h|--help) usage; exit 0 ;;
		*) die "unknown argument: $1 (try --help)" ;;
	esac
	shift
done

# shellcheck disable=SC2029  # remote commands are built client-side on purpose
ssh_run() { ssh "${SSH_OPTS[@]}" "$HOST" "$@"; }
scp_to() { scp -q "${SSH_OPTS[@]}" "$1" "$HOST:$2"; }

for cmd in ssh scp rsync tar curl gzip; do
	command -v "$cmd" >/dev/null 2>&1 || die "$cmd not found on this machine"
done
[ -f "$ROOT/project.godot" ] || die "run from the repository (project.godot not found)"
[ -f "$SERVICE_FILE" ] || die "missing $SERVICE_FILE"
[ -f "$DIR_SERVICE_FILE" ] || die "missing $DIR_SERVICE_FILE"
[ -f "$DIR_ENV_EXAMPLE" ] || die "missing $DIR_ENV_EXAMPLE"

log "target: $HOST"
log "app: $APP_DIR  godot: $GODOT_DIR  port: $PORT/udp"
ssh_run true || die "SSH to $HOST failed (key auth not available?)"
log "remote baseline:"
ssh_run "free -m | sed -n '1,2p'; df -h / | tail -n1" | sed 's/^/  /'

# ---------------------------------------------------------------- bundle ----
log "building source bundle"
"$ROOT/tools/export_server.sh" >/dev/null
[ -s "$BUNDLE" ] || die "bundle was not produced"

log "staging bundle"
case "$STAGE" in
	"$ROOT"/dist/*) ;;
	*) die "refusing to clean unexpected stage path: $STAGE" ;;
esac
rm -rf -- "$STAGE"
mkdir -p "$STAGE"
tar -xzf "$BUNDLE" -C "$STAGE"
[ -f "$STAGE/project.godot" ] || die "bundle extraction failed"

ssh_run "mkdir -p '$APP_DIR' '$GODOT_DIR'"

# ----------------------------------------------------------------- godot ----
install_godot() {
	if [ ! -f "$LOCAL_ZIP" ] || [ ! -s "$LOCAL_ZIP" ]; then
		download_godot
	fi
	log "uploading $(basename "$LOCAL_ZIP") ($(du -h "$LOCAL_ZIP" | cut -f1))"
	scp_to "$LOCAL_ZIP" "$REMOTE_ZIP"
	log "installing Godot to $GODOT_DIR/godot"
	ssh_run "set -e
		cd '$GODOT_DIR'
		rm -rf .tmp-godot
		mkdir -p .tmp-godot
		if command -v unzip >/dev/null 2>&1; then
			unzip -q -o '$REMOTE_ZIP' -d .tmp-godot
		else
			python3 -m zipfile -e '$REMOTE_ZIP' .tmp-godot
		fi
		BIN=\$(find .tmp-godot -type f -name 'Godot_v*linux.x86_64' | head -n1)
		[ -n \"\$BIN\" ] || { echo 'no Godot binary inside the zip' >&2; exit 1; }
		install -m 0755 \"\$BIN\" '$GODOT_DIR/godot'
		rm -rf .tmp-godot '$REMOTE_ZIP'
		'$GODOT_DIR/godot' --version | head -n1"
}

download_godot() {
	mkdir -p "$(dirname "$LOCAL_ZIP")"
	log "downloading $ZIP_NAME"
	if ! curl -fL --retry 3 --connect-timeout 20 --max-time 900 \
			-o "$LOCAL_ZIP.part" "$ZIP_URL"; then
		rm -f "$LOCAL_ZIP.part"
		die "could not download Godot ${GODOT_VERSION} from GitHub. Alternative: download ${ZIP_NAME} on another machine, copy it here, then run: GODOT_ZIP=/path/to/${ZIP_NAME} tools/deploy.sh"
	fi
	mv -f "$LOCAL_ZIP.part" "$LOCAL_ZIP"
}

if [ "$SKIP_GODOT" -eq 1 ]; then
	log "skipping Godot install (--skip-godot)"
	ssh_run "test -x '$GODOT_DIR/godot'" || die "$GODOT_DIR/godot is missing on the target"
else
	remote_version="$(ssh_run "if [ -x '$GODOT_DIR/godot' ]; then '$GODOT_DIR/godot' --version 2>/dev/null | head -n1; fi" || true)"
	if printf '%s' "$remote_version" | grep -q "${GODOT_VERSION}.stable"; then
		log "Godot already installed: $remote_version"
	else
		[ -n "$remote_version" ] && log "replacing Godot: $remote_version"
		install_godot
	fi
fi
godot_version="$(ssh_run "'$GODOT_DIR/godot' --version 2>/dev/null | head -n1" || true)"
[ -n "$godot_version" ] || die "$GODOT_DIR/godot does not run on the target"
log "godot: $godot_version"

# ------------------------------------------------------------------- sync ----
log "rsyncing project to $APP_DIR"
rsync -az --delete \
	--exclude='.godot/' \
	--exclude='.local/' \
	--exclude='.config/' \
	--exclude='.cache/' \
	--exclude='dist/' \
	--rsh="${RSYNC_RSH[*]}" \
	"$STAGE/" "$HOST:$APP_DIR/"

# ----------------------------------------------------------------- import ----
if [ "$SKIP_IMPORT" -eq 1 ]; then
	log "skipping --import (--skip-import)"
else
	log "importing resources (/opt/spirebreak/.godot)"
	ssh_run "set -e
		cd '$APP_DIR'
		LOG=\$(mktemp -p '$APP_DIR' .import.XXXXXX)
		if XDG_DATA_HOME='$APP_DIR/.local/share' XDG_CONFIG_HOME='$APP_DIR/.config' \
			GODOT_SILENCE_ROOT_WARNING=1 timeout 300 '$GODOT_DIR/godot' \
			--headless --path '$APP_DIR' --import >\"\$LOG\" 2>&1; then
			tail -n 4 \"\$LOG\"
			rm -f \"\$LOG\"
		else
			cat \"\$LOG\" >&2
			rm -f \"\$LOG\"
			exit 1
		fi
		test -f '$APP_DIR/.godot/global_script_class_cache.cfg'"
fi

# ---------------------------------------------------------------- systemd ----
log "installing systemd units"
scp_to "$SERVICE_FILE" "/etc/systemd/system/${SERVICE_NAME}.service"
scp_to "$DIR_SERVICE_FILE" "/etc/systemd/system/${DIR_SERVICE_NAME}.service"
ssh_run "systemctl daemon-reload \
	&& systemctl enable '${SERVICE_NAME}.service' '${DIR_SERVICE_NAME}.service' >/dev/null"

# The directory needs a shared secret. Keep an existing one; on first install generate
# 16 random bytes with coreutils (no extra packages) and never commit it.
log "installing directory env ($DIR_ENV_FILE)"
ssh_run "set -e
	mkdir -p '$DIR_ENV_DIR'
	if [ ! -s '$DIR_ENV_FILE' ]; then
		printf '# generated by tools/deploy.sh\nSPIREBREAK_DIR_SECRET=%s\n' \\
			\"\$(od -An -N16 -tx1 /dev/urandom | tr -d ' \\n')\" > '$DIR_ENV_FILE'
		chmod 600 '$DIR_ENV_FILE'
		echo 'generated $DIR_ENV_FILE'
	else
		echo 'kept existing $DIR_ENV_FILE'
	fi"

# Accounts, MMR and history. Never delete this directory: it is the only copy of the data
# on the host (systemd StateDirectory creates it if missing, deploy.sh only ensures it).
log "ensuring directory state dir (/var/lib/spirebreak)"
ssh_run "mkdir -p /var/lib/spirebreak && chmod 700 /var/lib/spirebreak"
ssh_run "if [ -s /var/lib/spirebreak/directory.json ]; then echo 'kept existing /var/lib/spirebreak/directory.json'; else echo 'no directory.json yet (fresh database)'; fi"
# Match checkpoints survive deployments: never delete them. The directory passes this same
# path to every room it spawns, so room restarts and directory restarts agree on the files.
log "ensuring room checkpoint dir (/var/lib/spirebreak/rooms)"
ssh_run "mkdir -p /var/lib/spirebreak/rooms && chmod 700 /var/lib/spirebreak/rooms"
ssh_run "echo \"checkpoints: \$(ls -1 /var/lib/spirebreak/rooms 2>/dev/null | wc -l) file(s)\""

has_serve="$(ssh_run "test -f '$APP_DIR/tools/serve.gd' && echo yes || echo no")"
has_directory="$(ssh_run "test -f '$APP_DIR/tools/directory.gd' && echo yes || echo no")"
if [ "$DO_RESTART" -eq 0 ]; then
	log "not restarting services (--no-restart)"
else
	if [ "$has_serve" = "yes" ] || [ "$FORCE_START" -eq 1 ]; then
		log "restarting ${SERVICE_NAME}.service"
		ssh_run "systemctl restart '${SERVICE_NAME}.service'"
	else
		# Workstream B has not landed tools/serve.gd yet. Keep the unit installed and
		# enabled, but do not leave a crash loop running.
		log "tools/serve.gd absent: unit installed+enabled, service not started"
		ssh_run "systemctl is-active --quiet '${SERVICE_NAME}.service' && systemctl stop '${SERVICE_NAME}.service' || true"
	fi
	if [ "$has_directory" = "yes" ] || [ "$FORCE_START" -eq 1 ]; then
		log "restarting ${DIR_SERVICE_NAME}.service"
		ssh_run "systemctl restart '${DIR_SERVICE_NAME}.service'"
	else
		log "tools/directory.gd absent: directory unit installed+enabled, not started"
	fi
	sleep 2
fi

# ------------------------------------------------------------ healthcheck ----
log "health check"
active="$(ssh_run "systemctl is-active '${SERVICE_NAME}.service' 2>/dev/null || true")"
enabled="$(ssh_run "systemctl is-enabled '${SERVICE_NAME}.service' 2>/dev/null || true")"
dir_active="$(ssh_run "systemctl is-active '${DIR_SERVICE_NAME}.service' 2>/dev/null || true")"
dir_enabled="$(ssh_run "systemctl is-enabled '${DIR_SERVICE_NAME}.service' 2>/dev/null || true")"
listening="$(ssh_run "ss -lun 2>/dev/null | awk '\$5 ~ /:${PORT}\$/ {print \$5}' | head -n1" || true)"
dir_listening="$(ssh_run "ss -ltn 2>/dev/null | awk '\$4 ~ /:${DIR_PORT}\$/ {print \$4}' | head -n1" || true)"
dir_health="$(ssh_run "curl -fsS --max-time 3 'http://127.0.0.1:${DIR_PORT}/health' 2>/dev/null || true")"
log "server: ${active:-unknown} (${enabled:-unknown})"
log "udp ${PORT}: ${listening:-not listening}"
log "directory: ${dir_active:-unknown} (${dir_enabled:-unknown})"
log "tcp ${DIR_PORT}: ${dir_listening:-not listening}  health=${dir_health:-none}"
if [ "$active" = "active" ]; then
	ssh_run "journalctl -u '${SERVICE_NAME}.service' -n 8 --no-pager" | sed 's/^/  /'
elif [ "$has_serve" = "yes" ]; then
	warn "service is not active; recent log:"
	ssh_run "journalctl -u '${SERVICE_NAME}.service' -n 20 --no-pager 2>/dev/null || true" | sed 's/^/  /'
else
	log "expected until tools/serve.gd lands (workstream B)"
fi
if [ "$dir_active" != "active" ] && [ "$has_directory" = "yes" ]; then
	warn "directory service is not active; recent log:"
	ssh_run "journalctl -u '${DIR_SERVICE_NAME}.service' -n 20 --no-pager 2>/dev/null || true" | sed 's/^/  /'
fi
ssh_run "free -m | sed -n '1,2p'; df -h / | tail -n1" | sed 's/^/  /'

if [ "$DO_SMOKE" -eq 1 ]; then
	log "smoke test: tools/sim_match.gd (seed=1, limit=600)"
	if ! smoke_out="$(ssh_run "cd '$APP_DIR' && XDG_DATA_HOME='$APP_DIR/.local/share' XDG_CONFIG_HOME='$APP_DIR/.config' \
		GODOT_SILENCE_ROOT_WARNING=1 timeout 600 '$GODOT_DIR/godot' \
		--headless --path '$APP_DIR' --fixed-fps 60 \
		-s tools/sim_match.gd -- seed=1 limit=600 hero=random")"; then
		printf '%s\n' "$smoke_out" >&2
		die "sim_match smoke test failed"
	fi
	printf '%s\n' "$smoke_out" | grep -E '^(LINEUP|RESULT|JUNGLE|TOWER)' || printf '%s\n' "$smoke_out" | tail -n 20
fi

log "done. update: tools/deploy.sh | rollback/logs: docs/DEPLOY.md"
