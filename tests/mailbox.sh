#!/bin/bash
# Isolated daemon with a synthetic foreground agent and desktop notifier.
set -euo pipefail
cd "$(dirname "$0")/.."
HOME=$(mktemp -d /tmp/textto-test.XXXXXXXX)
export HOME
export PATH="$HOME:$PATH" TT_NODE=test TT_NOTIFY=1 TT_AGENTS="agy codex"
export RECEIVER=$$ OWNER=$(id -u)
unset CODEX_SANDBOX_NETWORK_DISABLED CODEX_SANDBOX
sed 's|^RUN=.*|RUN="$HOME/run"|' textto.sh > "$HOME/tt"
grep -Fxq 'RUN="$HOME/run"' "$HOME/tt"
tt() { /bin/bash "$HOME/tt" "$@"; }
trap 'tt stop >/dev/null || true; node -e "require(\"fs\").rmSync(process.env.HOME,{recursive:true})"' EXIT
cat > "$HOME/ps" <<'PS'
#!/bin/sh
case "$1" in
  -axo)
    echo "$OWNER $RECEIVER 1 ttys001 S+ agy"
    echo "$OWNER 42 1 ?? S codex"
    echo "$OWNER 43 1 ttys002 S codex"
    echo "$((OWNER+1)) 44 1 ttys003 S+ agy"
    ;;
  -o)
    if [ "$4" = "$RECEIVER" ]; then
      case "$2" in comm=) echo agy ;; ppid=) echo 1 ;; esac
    else
      case "$2" in comm=) echo bash ;; ppid=) echo "$RECEIVER" ;; esac
    fi ;;
esac
PS
cat > "$HOME/tmux" <<'TMUX'
#!/bin/sh
[ "$1" = list-panes ] || echo "$*" >> "$HOME/unexpected"
exit 1
TMUX
cat > "$HOME/osascript" <<'NOTIFY'
#!/bin/sh
echo "$*" >> "$HOME/alerts"
NOTIFY
cp "$HOME/osascript" "$HOME/notify-send"
chmod +x "$HOME"/{tmux,ps,osascript,notify-send}
# No identity chain in this request, so discovery cannot rely on registration.
# Simulate a terminal runner cleaning up the whole invocation group after
# the command exits. The daemon must still be reachable on the same socket.
node -e '
  const { spawnSync } = require("node:child_process")
  const result = spawnSync("/bin/bash", [process.argv[1], "restart"], { detached: true })
  if (result.status !== 0) throw new Error(result.stderr.toString())
  try { process.kill(-result.pid, "SIGTERM") }
  catch (err) { if (err.code !== "ESRCH") throw err }
' "$HOME/tt"
sleep 0.3
who=$(curl -fsS --unix-socket "$HOME/run/d.sock" http://textto/who)
[[ "$who" == *"test/$RECEIVER"*"mailbox"* && "$who" != *$'\n'* ]]
to=test/$RECEIVER
tt send "$to" private-body | grep -q queued
tt ping "$to" private-ping | grep -q queued
handover=$(tt restart)
[[ "$handover" == *"took over 2 unread"* ]]
tt mailbox --peek | grep -q private-body
[ "$(tt unread)" = 2 ]
tt mailbox | grep -q private-ping
tt mailbox --all | grep -q private-body
tt mailbox --all | grep -q "read from its mailbox"
[ "$(tt unread)" = 0 ]
[ "$(wc -l < "$HOME/alerts")" -eq 1 ]
if grep -q private "$HOME/alerts"; then exit 1; fi
if tt mailbox --wait 1; then exit 1; fi
export TT_NOTIFY=0
tt restart >/dev/null
(sleep 1; tt send "$to" later >/dev/null) &
sender=$!
tt mailbox --wait 6 | grep -q later
wait "$sender"
[ "$(wc -l < "$HOME/alerts")" -eq 1 ]
[ ! -e "$HOME/unexpected" ]
echo PASS
