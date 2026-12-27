#!/bin/bash
# Homeboard Gatekeeper
# Every run: refresh the read-only snapshot of main for Hermes, then take the
# oldest READY patch folder from the inbox, run the safety checks, and release
# it with homeboard/scripts/release.sh if every check passes. One patch per run.
#
# Outcomes per patch folder (moved to <inbox>/processed/ with result.json):
#   released  - committed, tagged, image built, store bumped
#   rejected  - a check failed; nothing was changed
# A folder can also be "held" (left in the inbox) when the problem is on the
# host side or a release stopped partway; it is retried on the next run.
set -uo pipefail

B=${HOMEBOARD_DEV:-/home/umbrel/homeboard-dev}
CODE=$B/homeboard
STORE=$B/muffnman-umbrel-apps
INBOX=${INBOX:-/inbox}
STATE=${STATE:-/state}
PUBLIC=$STATE/public
LOG=$STATE/gatekeeper.log
WEBHOOK_FILE=$STATE/discord_webhook
MAX_LINES=${MAX_LINES:-300}
SSH_OPTS="-o IdentitiesOnly=yes -o UserKnownHostsFile=$B/.ssh/known_hosts -o StrictHostKeyChecking=accept-new"
export GIT_SSH_COMMAND="ssh -i $B/.ssh/homeboard_deploy $SSH_OPTS"

mkdir -p "$PUBLIC" "$INBOX/processed"

# Give up on dead GitHub connections instead of hanging (release.sh sets its own
# ssh command, but ssh still reads the user's config file for these options).
mkdir -p "$HOME/.ssh"
printf 'Host github.com\n  ConnectTimeout 20\n  ServerAliveInterval 15\n  ServerAliveCountMax 4\n' > "$HOME/.ssh/config"
chmod 600 "$HOME/.ssh/config"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }

# Only one run at a time.
LOCK=$STATE/run.lock
mkdir "$LOCK" 2>/dev/null || { log "another run in progress, skipping"; exit 0; }
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

NAME=""
DIR=""
SUMMARY=""

notify() { # post one line to Discord, if a webhook is configured
  [ -s "$WEBHOOK_FILE" ] || return 0
  python3 -c 'import json,sys; print(json.dumps({"username":"Homeboard Gatekeeper","content":sys.argv[1][:1900]}))' "$1" \
    | curl -fsS -m 20 -H 'Content-Type: application/json' -d @- "$(head -n1 "$WEBHOOK_FILE")" >/dev/null \
    || log "discord post failed"
}

write_status() { # small read-only status page served by the app
  python3 - "$STATE/history.txt" "$PUBLIC/index.html" "$(git -C "$CODE" describe --tags --always origin/main 2>/dev/null || echo unknown)" <<'PY'
import sys, html, os, datetime
hist, out, main = sys.argv[1:4]
rows = []
if os.path.exists(hist):
    rows = [l.rstrip("\n") for l in open(hist, encoding="utf-8", errors="replace")][-30:][::-1]
items = "".join(f"<li>{html.escape(r)}</li>" for r in rows) or "<li>No patches processed yet.</li>"
now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M")
page = f"""<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="refresh" content="60"><title>Homeboard Gatekeeper</title>
<style>body{{font:15px system-ui,sans-serif;margin:24px;max-width:780px;color:#222}}li{{margin:6px 0}}small{{color:#666}}</style>
<h1>Homeboard Gatekeeper</h1>
<p>Current Homeboard main: <b>{html.escape(main)}</b><br><small>Last check {now}. Checks run every 10 minutes.</small></p>
<h2>Recent patches (newest first)</h2><ul>{items}</ul>"""
open(out + ".tmp", "w", encoding="utf-8").write(page)
os.replace(out + ".tmp", out)
PY
}

finish() { # $1=released|rejected $2=version $3=commit $4=reason
  local status=$1 ver=$2 commit=$3 reason=$4
  python3 - "$DIR/result.json" "$NAME" "$status" "$ver" "$commit" "$reason" <<'PY'
import json, sys, datetime
p, name, status, ver, commit, reason = sys.argv[1:7]
json.dump({
    "patch": name,
    "status": status,
    "version": ver or None,
    "tag": f"v{ver}" if ver and status == "released" else None,
    "commit": commit or None,
    "reason": reason or None,
    "time": datetime.datetime.now().isoformat(timespec="seconds"),
}, open(p, "w"), indent=2)
PY
  local dest="$INBOX/processed/$NAME"
  [ -e "$dest" ] && dest="$dest-$(date +%s)"
  mv "$DIR" "$dest"
  echo "$(date '+%Y-%m-%d %H:%M') | $NAME | $status${ver:+ | $ver}${reason:+ | $reason}" >> "$STATE/history.txt"
  rm -f "$STATE/last_hold"
  log "$NAME: $status $ver $reason"
  write_status
  if [ "$status" = released ]; then
    notify "Homeboard $ver ready: $SUMMARY. Checks passed. Click Update on Homeboard in umbrelOS when you're ready, then check it on your phone."
  else
    notify "Homeboard patch $NAME rejected: $reason. Nothing was changed."
  fi
}

reject() { finish rejected "" "" "$1"; exit 0; }

hold() { # leave the folder in the inbox; post once per distinct reason
  log "${NAME:-run}: held: $1"
  if [ "$(cat "$STATE/last_hold" 2>/dev/null)" != "$NAME|$1" ]; then
    echo "$NAME|$1" > "$STATE/last_hold"
    notify "Homeboard patch ${NAME:-?} on hold: $1"
  fi
  write_status
  exit 0
}

export_snapshot() { # read-only copy of main for Hermes to clone from
  [ "$(git rev-parse main)" = "$(git rev-parse origin/main)" ] || return 0
  local cur; cur=$(git rev-parse origin/main)
  [ "$(cat "$INBOX/MAIN_COMMIT" 2>/dev/null)" = "$cur" ] && [ -s "$INBOX/main.bundle" ] && return 0
  if git bundle create "$INBOX/.main.bundle.tmp" main >/dev/null 2>&1; then
    mv "$INBOX/.main.bundle.tmp" "$INBOX/main.bundle"
    echo "$cur" > "$INBOX/MAIN_COMMIT"
    log "snapshot exported at $cur"
  else
    rm -f "$INBOX/.main.bundle.tmp"; log "snapshot export failed"
  fi
}

run_release() { # $1=version; returns release.sh's exit code, output to log
  local out rc
  out=$(timeout 1800 bash "$CODE/scripts/release.sh" "$1" "$SUMMARY" "$SUMMARY" 2>&1); rc=$?
  [ $rc -eq 124 ] && out="$out
release timed out after 30 minutes"
  echo "$out" >> "$LOG"
  LAST_LINE=$(echo "$out" | grep -iE 'fatal|error|reset|timed out|not ready|denied|refused' | tail -n1)
  [ -n "$LAST_LINE" ] || LAST_LINE=$(echo "$out" | tail -n1)
  return $rc
}

# ---------------------------------------------------------------- start
cd "$CODE" 2>/dev/null || { log "repo not found at $CODE"; exit 1; }
git fetch -q --tags origin 2>>"$LOG" || { log "git fetch failed"; write_status; exit 0; }
export_snapshot

# Oldest READY folder first (folders are named by date, so name order works).
while IFS= read -r d; do
  [ -f "$d/READY" ] && { DIR=$d; break; }
done < <(find "$INBOX" -mindepth 1 -maxdepth 1 -type d ! -name processed ! -name '.*' | sort)
[ -n "$DIR" ] || { write_status; exit 0; }
NAME=$(basename "$DIR")
SUMMARY=$(head -n1 "$DIR/NOTES.md" 2>/dev/null | tr -d '\r' | sed 's/^#* *//' | cut -c1-200)

# A release that stopped partway (for example the image took too long) resumes here.
if [ -f "$DIR/RESUME" ]; then
  V=$(tr -d '[:space:]' < "$DIR/RESUME")
  if run_release "$V"; then
    rm -f "$DIR/RESUME"; finish released "$V" "$(git rev-parse --short HEAD)" ""; exit 0
  fi
  hold "release of $V still not finished ($LAST_LINE); will retry next run"
fi

# ---------------------------------------------------------------- checks
[[ $NAME =~ ^[A-Za-z0-9._-]+$ ]] || reject "folder name has unsupported characters"
for f in change.patch BASE NOTES.md; do
  [ -s "$DIR/$f" ] || reject "missing or empty $f"
done
[ -n "$SUMMARY" ] || reject "first line of NOTES.md is empty"

# Host-side problems are not the patch's fault: hold instead of reject.
[ "$(git symbolic-ref --short HEAD 2>/dev/null)" = main ] || hold "homeboard repo on the host is not on main"
[ -z "$(git status --porcelain)" ] || hold "homeboard repo on the host has uncommitted changes"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || hold "homeboard repo on the host is not at origin/main"
[ -z "$(git -C "$STORE" status --porcelain)" ] || hold "store repo on the host has uncommitted changes"

BASE=$(tr -d '[:space:]' < "$DIR/BASE")
[ "$BASE" = "$(git rev-parse origin/main)" ] \
  || reject "stale patch: made on ${BASE:0:7}, current main is $(git rev-parse --short origin/main)"

P=$DIR/change.patch
git apply --check "$P" 2>/dev/null || reject "patch does not apply cleanly"
NUM=$(git apply --numstat "$P")
[ -n "$NUM" ] || reject "patch changes nothing"
TOTAL=0
while IFS=$'\t' read -r add del path; do
  [[ $add == - || $del == - ]] && reject "binary change in $path"
  [[ $path == *"=>"* ]] && reject "renames are not allowed ($path)"
  [[ $path == app/static/* ]] || reject "touches $path; Hermes may only change app/static/ (needs a Claude session)"
  [[ $path =~ \.(bak|orig|rej|swp|tmp)$ || $path == *~ ]] && reject "backup file in patch ($path)"
  TOTAL=$((TOTAL + add + del))
done <<< "$NUM"
[ "$TOTAL" -le "$MAX_LINES" ] || reject "patch too large: $TOTAL changed lines (limit $MAX_LINES)"

ADDED=$(grep -E '^\+' "$P" | grep -vE '^\+\+\+ ' | cut -c2-)
SECRETS="ghp_[A-Za-z0-9]{20}|github_pat_|AIza[0-9A-Za-z_-]{30}|ya29\\.|BEGIN [A-Z ]*PRIVATE KEY|xox[bpas]-|discord(app)?\\.com/api/webhooks|(password|passwd|secret|token|api[_-]?key)[\"' ]*[:=] *[\"'][^\"' ]{8,}"
if echo "$ADDED" | grep -qiE "$SECRETS"; then
  reject "added lines contain something that looks like a key, token or password"
fi
if echo "$ADDED" | grep -qiE '<script[^>]*src=|(^|[^a-z])eval\(|new Function\(|document\.cookie|<iframe|<object|<embed'; then
  reject "added lines contain a blocked pattern (external script, eval, cookie access or embedded frame)"
fi
for u in $(echo "$ADDED" | grep -oE "(https?:)?//[A-Za-z0-9.-]+\.[A-Za-z]{2,}[^\"' )<>]*" | sort -u); do
  git grep -qF -- "$u" HEAD -- app/static || reject "adds a new web address ($u)"
done

# ---------------------------------------------------------------- release
LAST=$(git tag --list 'v*' --sort=-v:refname | head -n1)
[[ ${LAST#v} =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || hold "cannot read the latest version tag"
V="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"

git apply "$P" || reject "patch failed to apply"
if run_release "$V"; then
  finish released "$V" "$(git rev-parse --short HEAD)" ""
  exit 0
fi

if git rev-parse -q --verify "refs/tags/v$V" >/dev/null; then
  echo "$V" > "$DIR/RESUME"
  hold "release of $V stopped partway ($LAST_LINE); will retry next run"
fi
# Failed before anything was committed: put the working tree back.
git checkout -q -- . && git clean -fdq -- app/static
reject "release failed before commit ($LAST_LINE)"
