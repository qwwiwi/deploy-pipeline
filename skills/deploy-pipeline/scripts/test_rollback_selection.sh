#!/usr/bin/env bash
# Offline test for deploy.example.sh: no real server, no network.
# Fake ssh, rsync, curl and date run everything in a temp folder that plays the server.
#
# Cases:
#   1. releases A (ok), B (failed), C (current): --rollback must pick A, not B
#   2. deploy A ok, deploy B fails the health check, deploy C ok, then --rollback: lands on A
#   3. empty BACKUP_CMD without SKIP_BACKUP=yes: the deploy stops before uploading anything
#   4. shared/.env on the server shows up as .env inside the new release
#
# Run: bash test_rollback_selection.sh   (prints PASS or FAIL lines, exit code 0 only if all pass)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY="$SCRIPT_DIR/deploy.example.sh"
[ -f "$DEPLOY" ] || { echo "deploy.example.sh not found next to this test" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

# --- fake tools -------------------------------------------------------------
BIN="$TMP/bin"
mkdir -p "$BIN"

# ssh [-o opt] target 'command' -> run the command locally
cat > "$BIN/ssh" <<'STUB'
#!/usr/bin/env bash
exec bash -c "${*: -1}"
STUB

# rsync ... src/ host:dst/ -> plain local copy
cat > "$BIN/rsync" <<'STUB'
#!/usr/bin/env bash
src="${*: -2:1}"; dst="${*: -1}"; dst="${dst#*:}"
mkdir -p "$dst" && cp -a "$src". "$dst"
STUB

# curl -> 200 if the release behind current has a file "health" with "ok", else 500
cat > "$BIN/curl" <<'STUB'
#!/usr/bin/env bash
if [ "$(cat "$FAKE_APP_DIR/current/health" 2>/dev/null)" = "ok" ]; then printf 200; else printf 500; fi
STUB

# date -> a new day on every call, so release ids are unique and sorted by time
cat > "$BIN/date" <<'STUB'
#!/usr/bin/env bash
n=$(( $(cat "$FAKE_CLOCK" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FAKE_CLOCK"
printf '202611%02d000000\n' "$n"
STUB
chmod +x "$BIN"/*

export PATH="$BIN:$PATH"
export FAKE_CLOCK="$TMP/clock"
export STAGING_SSH="fake-host" STAGING_URL="http://staging.invalid" RESTART_CMD="true"
export HEALTH_TRIES=1 HEALTH_SLEEP=0

# The deploy script reads deploy.env next to itself, so run a private copy.
cp "$DEPLOY" "$TMP/deploy.sh"

current_of() { basename "$(readlink "$1/current")"; }

# --- case 1: prepared releases folder ----------------------------------------
APP1="$TMP/app1"
mkdir -p "$APP1/releases"
A=20261101000000-aaaa111; B=20261102000000-bbbb222; C=20261103000000-cccc333
for r in "$A" "$B" "$C"; do mkdir -p "$APP1/releases/$r"; echo ok > "$APP1/releases/$r/health"; done
echo broken > "$APP1/releases/$B/health"
mv "$APP1/releases/$B" "$APP1/releases/$B.failed"   # how the deploy script marks a failed release
ln -s "releases/$C" "$APP1/current"

if FAKE_APP_DIR="$APP1" STAGING_DIR="$APP1" bash "$TMP/deploy.sh" staging --rollback >"$TMP/case1.log" 2>&1 \
   && [ "$(current_of "$APP1")" = "$A" ]; then
  pass "case 1: rollback skips the failed release and picks A"
else
  fail "case 1: expected current -> $A, got $(current_of "$APP1") (log: $(tail -n 1 "$TMP/case1.log"))"
fi

# --- case 2: the whole story through the deploy script ----------------------
APP2="$TMP/app2"
REPO="$TMP/repo"
BUILD="$TMP/build"
mkdir -p "$APP2" "$BUILD"
git init -q --bare "$TMP/remote.git"
git init -q "$REPO"
git -C "$REPO" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
git -C "$REPO" remote add origin "$TMP/remote.git"
git -C "$REPO" push -q origin HEAD:refs/heads/main 2>/dev/null
git -C "$REPO" fetch -q origin

deploy_with() {  # $1 = ok|broken
  echo "$1" > "$BUILD/health"
  (cd "$REPO" && FAKE_APP_DIR="$APP2" STAGING_DIR="$APP2" BUILD_CMD="true" BUILD_DIR="$BUILD" \
     SKIP_BACKUP=yes bash "$TMP/deploy.sh" staging) >>"$TMP/case2.log" 2>&1
}

deploy_with ok     || fail "case 2: first deploy (A) should succeed"
A2="$(current_of "$APP2")"
if deploy_with broken; then fail "case 2: broken deploy (B) should exit with an error"; fi
[ "$(current_of "$APP2")" = "$A2" ] || fail "case 2: after the failed deploy current should be back on A"
deploy_with ok     || fail "case 2: third deploy (C) should succeed"

if FAKE_APP_DIR="$APP2" STAGING_DIR="$APP2" bash "$TMP/deploy.sh" staging --rollback >>"$TMP/case2.log" 2>&1 \
   && [ "$(current_of "$APP2")" = "$A2" ]; then
  pass "case 2: deploy A ok, B failed, C ok, rollback lands on A"
else
  fail "case 2: expected current -> $A2, got $(current_of "$APP2") (log: $(tail -n 1 "$TMP/case2.log"))"
fi

# --- case 3: no backup command, no explicit skip -> no deploy ----------------
APP3="$TMP/app3"
mkdir -p "$APP3"
echo ok > "$BUILD/health"
if (cd "$REPO" && FAKE_APP_DIR="$APP3" STAGING_DIR="$APP3" BUILD_CMD="true" BUILD_DIR="$BUILD" \
      BACKUP_CMD="" SKIP_BACKUP="" bash "$TMP/deploy.sh" staging) >"$TMP/case3.log" 2>&1; then
  fail "case 3: deploy without BACKUP_CMD and without SKIP_BACKUP=yes should stop"
elif [ -n "$(ls -A "$APP3/releases" 2>/dev/null)" ]; then
  fail "case 3: deploy stopped, but a release was uploaded anyway"
else
  pass "case 3: no backup command and no SKIP_BACKUP=yes -> nothing deployed"
fi

# --- case 4: shared/.env is linked into the release --------------------------
APP4="$TMP/app4"
mkdir -p "$APP4/shared"
echo "KEY=placeholder" > "$APP4/shared/.env"
(cd "$REPO" && FAKE_APP_DIR="$APP4" STAGING_DIR="$APP4" BUILD_CMD="true" BUILD_DIR="$BUILD" \
   SKIP_BACKUP=yes bash "$TMP/deploy.sh" staging) >"$TMP/case4.log" 2>&1 || true
if [ -L "$APP4/current/.env" ] && [ "$(readlink -f "$APP4/current/.env")" = "$(readlink -f "$APP4/shared/.env")" ]; then
  pass "case 4: current/.env points to shared/.env"
else
  fail "case 4: current/.env is not a link to shared/.env (log: $(tail -n 1 "$TMP/case4.log"))"
fi

if [ "$FAILS" -eq 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi
