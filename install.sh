#!/usr/bin/env bash
# opencode-unlimited-setup — reproduce the OpenCode Unlimited lane on Linux
# without systemd (containers, minimal VMs, CI boxes).
#
# What it does:
#   1. Deploys the upstream scripts + python proxy modules
#   2. Installs Cloudflare WARP (if missing) and starts warp-svc manually
#   3. Connects WARP in isolated proxy mode (MASQUE) on 127.0.0.1:40000
#   4. Creates the `opencode` CLI shim (per-launch lane proxy)
#   5. Starts a persistent service proxy on 127.0.0.1:41987
#   6. Wires ~/.config/opencode/service.json with proxy keys
#   7. Creates the `opencode-desktop` wrapper with --proxy-server
#   8. Starts keeper + guard as background processes
#
# Usage:  bash install.sh
set -u

BRAND="opencode-unlimited"
DEST="${XDG_DATA_HOME:-$HOME/.local/share}/$BRAND"
BIN_DIR="${XDG_BIN_HOME:-$HOME/.local/bin}"
REPO_URL="https://github.com/ShadowySphinX/Opencode-Unlimited-Limit-Bypass-"
REPO_DIR="${OUC_SRC:-$HOME/$BRAND-src}"
SERVICE_PORT="${OUC_SERVICE_PROXY_PORT:-41987}"
WARP_PROXY_PORT="${OUC_WARP_PROXY_PORT:-40000}"

say(){ echo "  $*"; }
ok(){ echo "  [ok] $*"; }
bad(){ echo "  [!!] $*"; }
die(){ bad "$*"; exit 1; }

[ "$(id -u)" = 0 ] && die "run as a normal user, not root"
command -v python3 >/dev/null 2>&1 || die "python3 required"
command -v curl >/dev/null 2>&1 || die "curl required"

echo ""
echo "  ============================================"
echo "  OpenCode Unlimited — Linux setup (no systemd)"
echo "  ============================================"
echo ""

# ---------------------------------------------------------------- source
if [ -d "$REPO_DIR/scripts" ]; then
  ok "source repo found: $REPO_DIR"
else
  say "cloning upstream: $REPO_URL"
  git clone "$REPO_URL" "$REPO_DIR" >/dev/null 2>&1 || die "clone failed"
  ok "cloned to $REPO_DIR"
fi

# ---------------------------------------------------------------- deploy
mkdir -p "$DEST/scripts" "$DEST/python" "$BIN_DIR"
cp "$REPO_DIR/scripts/"*.sh "$DEST/scripts/"
cp "$REPO_DIR/src/ouc_common.py" "$REPO_DIR/src/zen_proxy.py" \
   "$REPO_DIR/src/proxy_chain.py" "$REPO_DIR/src/tor_manager.py" "$DEST/python/"
chmod +x "$DEST/scripts/"*.sh
chmod 644 "$DEST/python/"*.py
ok "scripts + python modules deployed to $DEST"

# ---------------------------------------------------------------- warp-cli
if ! command -v warp-cli >/dev/null 2>&1; then
  say "installing cloudflare-warp"
  if command -v apt-get >/dev/null 2>&1; then
    curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
      | sudo gpg --yes --dearmor -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg >/dev/null 2>&1
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $(. /etc/os-release; echo "$VERSION_CODENAME") main" \
      | sudo tee /etc/apt/sources.list.d/cloudflare-client.list >/dev/null
    sudo apt-get update -qq >/dev/null 2>&1
    sudo apt-get install -y -qq cloudflare-warp >/dev/null 2>&1
  else
    die "install cloudflare-warp for your distro, then rerun"
  fi
fi
command -v warp-cli >/dev/null 2>&1 || die "warp-cli still missing"
ok "warp-cli present"

# ---------------------------------------------------------------- warp daemon
if ! pgrep -f "/usr/bin/warp-svc" >/dev/null 2>&1; then
  say "starting warp-svc directly (no systemd)"
  sudo nohup /usr/bin/warp-svc >/tmp/warp-svc.log 2>&1 &
  sleep 3
fi
pgrep -f "/usr/bin/warp-svc" >/dev/null 2>&1 || die "warp-svc failed to start"
ok "warp-svc running"

# ---------------------------------------------------------------- warp config
sudo warp-cli --accept-tos registration new >/dev/null 2>&1 || true
sudo warp-cli --accept-tos tunnel protocol set MASQUE >/dev/null 2>&1
sudo warp-cli --accept-tos mode proxy >/dev/null 2>&1
sudo warp-cli --accept-tos proxy port "$WARP_PROXY_PORT" >/dev/null 2>&1
sudo warp-cli --accept-tos connect >/dev/null 2>&1
CONNECTED=0
for _ in $(seq 1 15); do
  sleep 2
  sudo warp-cli --accept-tos status 2>/dev/null | head -1 | grep -q Connected && { CONNECTED=1; break; }
done
[ "$CONNECTED" = 1 ] && ok "WARP connected (proxy mode, MASQUE, port $WARP_PROXY_PORT)" \
  || bad "WARP not connected yet — the keeper will retry"

# ---------------------------------------------------------------- CLI shim
REAL_OC=""
for c in /usr/local/bin/opencode /usr/bin/opencode "$HOME/.opencode/bin/opencode"; do
  [ -x "$c" ] || continue
  grep -qs "zen-lane" "$c" && continue
  REAL_OC="$c"; break
done
if [ -z "$REAL_OC" ]; then
  say "opencode CLI not found — installing"
  curl -fsSL https://opencode.ai/install 2>/dev/null | bash >/dev/null 2>&1
  for c in "$HOME/.opencode/bin/opencode" /usr/local/bin/opencode /usr/bin/opencode; do
    [ -x "$c" ] && { REAL_OC="$c"; break; }
  done
fi
[ -n "$REAL_OC" ] || die "opencode CLI missing"
printf '#!/usr/bin/env bash\nexport OUC_DEST="%s"\nexport OUC_REAL_BIN="%s"\nexec bash "%s/scripts/zen-lane.sh" "$@"\n' \
  "$DEST" "$REAL_OC" "$DEST" > "$BIN_DIR/opencode"
chmod +x "$BIN_DIR/opencode"
ok "opencode shim -> lane ($REAL_OC)"

# ---------------------------------------------------------------- service proxy 41987
PIDF="$DEST/service-proxy.pid"
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then
  ok "service proxy already running (pid $(cat "$PIDF"))"
else
  PYTHONPATH="$DEST/python" nohup python3 "$DEST/python/zen_proxy.py" "$SERVICE_PORT" \
    > "$DEST/service-proxy.log" 2>&1 &
  echo $! > "$PIDF"
  sleep 2
  ok "service proxy started on 127.0.0.1:$SERVICE_PORT (pid $(cat "$PIDF"))"
fi

# ---------------------------------------------------------------- service.json
python3 - "$SERVICE_PORT" <<'PY'
import json, shutil, sys
from pathlib import Path
port = sys.argv[1]
proxy = f"http://127.0.0.1:{port}"
merge = {
    "HTTPS_PROXY": proxy, "https_proxy": proxy,
    "HTTP_PROXY": proxy, "http_proxy": proxy,
    "no_proxy": "127.0.0.1,localhost,::1",
}
for f in Path.home().glob(".config/opencode/service.json"):
    if not f.exists():
        continue
    b = f.with_suffix(".json.bak")
    if not b.exists():
        shutil.copy2(f, b)
    try:
        d = json.loads(f.read_text())
    except Exception:
        d = {}
    d.update(merge)
    f.write_text(json.dumps(d, indent=2) + "\n")
    print(f"  [ok] wired {f}")
PY

# ---------------------------------------------------------------- desktop wrapper
DESKTOP_REAL=""
for c in /usr/local/bin/opencode-desktop "$HOME/.local/bin/opencode-desktop" \
         /data/opencode-runtime/opt/OpenCode/ai.opencode; do
  [ -x "$c" ] || continue
  grep -qs "proxy-server" "$c" && continue
  DESKTOP_REAL="$c"; break
done
if [ -n "$DESKTOP_REAL" ]; then
  cat > "$BIN_DIR/opencode-desktop" <<EOF
#!/usr/bin/env bash
# OpenCode Desktop through the local WARP lane (port $SERVICE_PORT)
PROXY="http://127.0.0.1:$SERVICE_PORT"
REAL="$DESKTOP_REAL"
export HTTP_PROXY="\$PROXY" HTTPS_PROXY="\$PROXY" http_proxy="\$PROXY" https_proxy="\$PROXY"
export NO_PROXY="127.0.0.1,localhost,::1" no_proxy="127.0.0.1,localhost,::1"
exec "\$REAL" --proxy-server="\$PROXY" --proxy-bypass-list="127.0.0.1;localhost;::1;*.local" "\$@"
EOF
  chmod +x "$BIN_DIR/opencode-desktop"
  ok "opencode-desktop wrapper -> 127.0.0.1:$SERVICE_PORT"
else
  bad "opencode-desktop not found — desktop wrapper skipped"
fi

# ---------------------------------------------------------------- keeper + guard
export OUC_DEST="$DEST" OUC_WARP_MODE=proxy OUC_PAUSE_FILE="$DEST/keeper.pause" OUC_WARP_BIN=/usr/bin/warp-cli
if ! pgrep -f "warp-keeper.sh" >/dev/null 2>&1; then
  nohup bash "$DEST/scripts/warp-keeper.sh" > "$DEST/keeper.out" 2>&1 &
  ok "keeper started (pid $!)"
else
  ok "keeper already running"
fi
if ! pgrep -f "zen-guard.sh" >/dev/null 2>&1; then
  nohup bash "$DEST/scripts/zen-guard.sh" > "$DEST/guard.out" 2>&1 &
  ok "guard started (pid $!)"
else
  ok "guard already running"
fi

# ---------------------------------------------------------------- PATH
case ":$PATH:" in
  *":$BIN_DIR:"*) ok "PATH already has $BIN_DIR" ;;
  *) say "add to ~/.bashrc:  export PATH=\"$BIN_DIR:\$PATH\"" ;;
esac

echo ""
echo "  DONE."
echo "  CLI:      opencode"
echo "  Desktop:  opencode-desktop"
echo "  Health:   OUC_DEST=$DEST bash $DEST/scripts/doctor.sh"
echo ""
