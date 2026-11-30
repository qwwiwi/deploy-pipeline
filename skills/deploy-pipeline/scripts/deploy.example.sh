#!/usr/bin/env bash
# EXAMPLE deploy script for a solo project on a plain VPS. Read it, adapt it, try it on staging first.
#
# What it does, in order:
#   1. preflight: clean git tree, the commit already exists on the remote, required settings present
#   2. build locally (never on the server)
#   3. backup on the server: remember the current release, run your backup command (e.g. a DB dump).
#      No BACKUP_CMD means no deploy, unless you set SKIP_BACKUP=yes on purpose (owner agreed)
#   4. rsync the build into a NEW folder <APP_DIR>/releases/<release-id>, link shared/.env into it
#   5. switch the <APP_DIR>/current symlink to the new release and restart the app
#   6. health check of the live URL (redirects are followed, the final answer must be HTTP 200);
#      on failure switch back to the previous release automatically and rename the broken one
#      to <release-id>.failed, so --rollback never picks it later
#
# Usage:
#   deploy.example.sh staging
#   CONFIRM_PROD=yes deploy.example.sh production     # only after the owner said «да, на прод»
#   deploy.example.sh staging --rollback              # switch back to the previous release
#
# Settings come from deploy.env next to this script (copy deploy.env.example) or from the
# environment. Secrets never go here: ssh uses your normal ssh keys and ~/.ssh/config.
#
# Server layout this script expects (created on the first run, except shared/):
#   <APP_DIR>/releases/<release-id>/   one folder per deploy, old ones stay for rollback
#   <APP_DIR>/releases/<release-id>.failed/   a release that failed its health check (kept for diagnosis)
#   <APP_DIR>/current -> releases/<release-id>   what the app actually runs (point your process manager here)
#   <APP_DIR>/shared/                  files that survive deploys (.env, uploads) – managed by you, not by this script;
#                                      if shared/.env exists, each release gets .env -> shared/.env
#   <APP_DIR>/backups/                 output of BACKUP_CMD, if you set one
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { echo "[deploy] $*"; }
die() { echo "[deploy] ERROR: $*" >&2; exit 1; }

usage() {
  echo "usage: $0 staging|production [--rollback]" >&2
  exit 2
}

[ "$#" -ge 1 ] || usage
TARGET="$1"
MODE="${2:-deploy}"
case "$MODE" in
  deploy|--rollback) ;;
  *) usage ;;
esac

if [ -f "$SCRIPT_DIR/deploy.env" ]; then
  log "loading settings from $SCRIPT_DIR/deploy.env"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/deploy.env"
fi

case "$TARGET" in
  staging)
    SSH_TARGET="${STAGING_SSH:-}"
    APP_DIR="${STAGING_DIR:-}"
    BASE_URL="${STAGING_URL:-}"
    ;;
  production)
    SSH_TARGET="${PROD_SSH:-}"
    APP_DIR="${PROD_DIR:-}"
    BASE_URL="${PROD_URL:-}"
    if [ "${CONFIRM_PROD:-}" != "yes" ]; then
      die "production needs CONFIRM_PROD=yes – set it only after the owner approved this exact deploy"
    fi
    ;;
  *) usage ;;
esac

BUILD_CMD="${BUILD_CMD:-}"
BUILD_DIR="${BUILD_DIR:-}"
RESTART_CMD="${RESTART_CMD:-}"
HEALTH_PATH="${HEALTH_PATH:-/}"
BACKUP_CMD="${BACKUP_CMD:-}"
SKIP_BACKUP="${SKIP_BACKUP:-}"
HEALTH_TRIES="${HEALTH_TRIES:-10}"
HEALTH_SLEEP="${HEALTH_SLEEP:-3}"

for name in SSH_TARGET APP_DIR BASE_URL RESTART_CMD; do
  [ -n "${!name}" ] || die "setting for $name is empty (see deploy.env.example)"
done

# Quote a value for the remote shell.
q() { printf '%q' "$1"; }

remote() {
  ssh -o BatchMode=yes "$SSH_TARGET" "$1"
}

restart_app() {
  log "restarting the app on $TARGET"
  remote "cd $(q "$APP_DIR/current") && $RESTART_CMD"
}

health_check() {
  local url="${BASE_URL%/}$HEALTH_PATH"
  local i code
  for i in $(seq 1 "$HEALTH_TRIES"); do
    # -L follows redirects (http -> https, / -> /login); %{http_code} is the code of the last answer.
    code="$(curl -sS -L -o /dev/null -w '%{http_code}' --max-time 10 "$url" || true)"
    if [ "$code" = "200" ]; then
      log "health check ok: $url -> $code (try $i)"
      return 0
    fi
    log "health check: $url -> ${code:-no answer} (try $i of $HEALTH_TRIES)"
    sleep "$HEALTH_SLEEP"
  done
  return 1
}

# Print the release folder the current symlink points to (empty if none).
current_release() {
  remote "readlink $(q "$APP_DIR/current") 2>/dev/null || true"
}

# Point current at releases/<id> atomically (new symlink, then rename over the old one).
switch_to() {
  local rel="$1"
  log "switching current -> $rel"
  remote "cd $(q "$APP_DIR") && test -d $(q "$rel") && ln -sfn $(q "$rel") current.new && mv -T current.new current"
}

# Rename releases/<id> to releases/<id>.failed so --rollback skips it.
mark_failed() {
  local id="$1"
  log "marking release $id as failed: releases/$id.failed"
  remote "cd $(q "$APP_DIR/releases") && mv -T $(q "$id") $(q "$id.failed")"
}

rollback() {
  local cur cur_id prev_id
  cur="$(current_release)"
  [ -n "$cur" ] || die "no current release on $TARGET, nothing to roll back"
  cur_id="$(basename "$cur")"
  # Release ids start with a UTC timestamp, so sorting them by name sorts them by time.
  # Releases marked <id>.failed did not pass their health check and are never a rollback target.
  prev_id="$(remote "ls -1 $(q "$APP_DIR/releases")" | sort | awk -v c="$cur_id" '!/\.failed$/ && $0 < c' | tail -n 1)"
  [ -n "$prev_id" ] || die "no release older than $cur_id on $TARGET"
  local prev="releases/$prev_id"
  switch_to "$prev"
  restart_app
  if health_check; then
    log "rolled back $TARGET to $prev"
  else
    die "rolled back to $prev but the health check still fails – look at the server logs"
  fi
}

if [ "$MODE" = "--rollback" ]; then
  rollback
  exit 0
fi

[ -n "$BUILD_CMD" ] || die "BUILD_CMD is empty (see deploy.env.example)"
[ -n "$BUILD_DIR" ] || die "BUILD_DIR is empty (see deploy.env.example)"

# 1. Preflight: deploy only what is committed and pushed.
log "preflight"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "run this from inside your git repository"
if [ -n "$(git status --porcelain)" ]; then
  die "uncommitted changes – commit them (or stash) first; deploy only from git"
fi
git fetch --quiet
if [ -z "$(git branch -r --contains HEAD)" ]; then
  die "commit $(git rev-parse --short HEAD) is not on the remote yet – push it first"
fi
RELEASE_ID="$(date -u +%Y%m%d%H%M%S)-$(git rev-parse --short HEAD)"
log "release id: $RELEASE_ID"

# 2. Build locally.
log "building locally: $BUILD_CMD"
bash -c "$BUILD_CMD"
[ -d "$BUILD_DIR" ] || die "build folder $BUILD_DIR not found after the build"

# 3. Backup on the server before anything changes.
PREV_RELEASE="$(current_release)"
log "current release on $TARGET: ${PREV_RELEASE:-none}"
remote "mkdir -p $(q "$APP_DIR/releases") $(q "$APP_DIR/backups")"
if [ -n "$BACKUP_CMD" ]; then
  log "running backup on the server"
  remote "cd $(q "$APP_DIR") && $BACKUP_CMD"
elif [ "$SKIP_BACKUP" = "yes" ]; then
  log "WARNING: SKIP_BACKUP=yes – only the previous release folder is kept, data (database, uploads) is NOT backed up"
else
  die "BACKUP_CMD is empty – no backup, no deploy. Set BACKUP_CMD, or SKIP_BACKUP=yes only if the owner agreed to deploy without a data backup"
fi

# 4. Upload into a fresh release folder.
log "uploading $BUILD_DIR to $SSH_TARGET:$APP_DIR/releases/$RELEASE_ID"
rsync -az --delete -e "ssh -o BatchMode=yes" "$BUILD_DIR/" "$SSH_TARGET:$APP_DIR/releases/$RELEASE_ID/"
# The build has no .env (it is not in git); give the release a link to the one in shared/.
remote "if [ -f $(q "$APP_DIR/shared/.env") ]; then ln -sfn $(q "$APP_DIR/shared/.env") $(q "$APP_DIR/releases/$RELEASE_ID/.env"); fi"

# 5. Switch and restart.
switch_to "releases/$RELEASE_ID"
restart_app

# 6. Live check; roll back on failure.
if health_check; then
  log "deployed $RELEASE_ID to $TARGET"
  exit 0
fi

log "health check failed after deploy"
if [ -n "$PREV_RELEASE" ]; then
  log "switching back to $PREV_RELEASE"
  switch_to "$PREV_RELEASE"
  restart_app
  mark_failed "$RELEASE_ID"
  if health_check; then
    die "deploy of $RELEASE_ID failed, rolled back to $PREV_RELEASE (the site works again)"
  fi
  die "deploy of $RELEASE_ID failed AND the rollback to $PREV_RELEASE does not pass the health check – act now"
fi
# Nothing to go back to: mark the release anyway and keep current pointing at it under the new name.
mark_failed "$RELEASE_ID"
switch_to "releases/$RELEASE_ID.failed"
die "deploy of $RELEASE_ID failed and there is no previous release to go back to"
