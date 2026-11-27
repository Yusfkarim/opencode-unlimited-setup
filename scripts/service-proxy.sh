#!/usr/bin/env bash
# Start/stop/status the persistent service proxy on 127.0.0.1:41987.
# Used by OpenCode Desktop and by the background opencode service.
set -u

DEST="${OUC_DEST:-${XDG_DATA_HOME:-$HOME/.local/share}/opencode-unlimited}"
PORT="${OUC_SERVICE_PROXY_PORT:-41987}"
PIDF="$DEST/service-proxy.pid"
LOG="$DEST/service-proxy.log"
PYPROXY="$DEST/python/zen_proxy.py"

case "${1:-start}" in
  start)
    if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then
      echo "already running (pid $(cat "$PIDF"))"; exit 0
    fi
    [ -f "$PYPROXY" ] || { echo "missing $PYPROXY" >&2; exit 1; }
    PYTHONPATH="$DEST/python" nohup python3 "$PYPROXY" "$PORT" > "$LOG" 2>&1 &
    echo $! > "$PIDF"
    sleep 2
    if kill -0 "$(cat "$PIDF")" 2>/dev/null; then
      echo "started on 127.0.0.1:$PORT (pid $(cat "$PIDF"))"
    else
      echo "failed to start — see $LOG" >&2; exit 1
    fi
    ;;
  stop)
    if [ -f "$PIDF" ]; then
      kill "$(cat "$PIDF")" 2>/dev/null || true
      rm -f "$PIDF"
      echo "stopped"
    else
      echo "not running"
    fi
    ;;
  status)
    if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then
      echo "running (pid $(cat "$PIDF")) on 127.0.0.1:$PORT"
    else
      echo "not running"; exit 1
    fi
    ;;
  *)
    echo "usage: $0 {start|stop|status}" >&2; exit 2
    ;;
esac
