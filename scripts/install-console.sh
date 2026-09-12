#!/usr/bin/env bash
# Install the SMT operator console so it starts on login and opens from an icon.
#
# Run this ONCE. After it, the machine needs no terminal: the console is already
# running when you log in, and the desktop icon opens it.
#
#   ./scripts/install-console.sh
#
# It installs into the current user's home only -- no sudo, nothing system-wide, and
# `--uninstall` removes exactly what it added.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNIT="$HOME/.config/systemd/user/smt-console.service"
ICON="$HOME/.local/share/applications/smt-console.desktop"
GANTRY="${SMT_GANTRY_IP:-192.168.1.116}"
HEAD="${SMT_HEAD_IP:-192.168.2.116}"
BIND="${SMT_CONSOLE_BIND:-127.0.0.1:8080}"

if [[ "${1:-}" == "--uninstall" ]]; then
  systemctl --user disable --now smt-console.service 2>/dev/null || true
  rm -f "$UNIT" "$ICON"
  systemctl --user daemon-reload 2>/dev/null || true
  echo "removed: $UNIT"
  echo "removed: $ICON"
  exit 0
fi

echo "building the console (release)…"
cargo build --release --manifest-path "$REPO/Cargo.toml" -p smt-link --bin console

mkdir -p "$(dirname "$UNIT")" "$(dirname "$ICON")"

# NOTE: the service starts DISARMED. Arming happens in the browser, by a person who
# confirms they are standing at the machine. A unit file cannot make that promise, so it
# must not be able to grant it -- there is deliberately no --arm here.
cat > "$UNIT" <<UNITEOF
[Unit]
Description=SMT operator console (disarmed; arm from the browser)
After=network-online.target

[Service]
Type=simple
ExecStart=$REPO/target/release/console --ip $GANTRY --head-ip $HEAD --bind $BIND
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
UNITEOF

cat > "$ICON" <<ICONEOF
[Desktop Entry]
Type=Application
Name=SMT machine console
Comment=Operator panel for the pick-and-place machine
Exec=xdg-open http://$BIND
Icon=applications-engineering
Terminal=false
Categories=Utility;
ICONEOF

systemctl --user daemon-reload
systemctl --user enable smt-console.service

# RESTART, not `enable --now`. `--now` starts a stopped service and does NOTHING to a
# running one, so re-running this script after a `git pull` would rebuild the binary,
# print "running", and leave the OLD process serving -- an update that silently does
# nothing while reporting success. Restart is unconditional for exactly that reason.
systemctl --user restart smt-console.service
sleep 1

echo
if systemctl --user is-active --quiet smt-console.service; then
  echo "running.  open:  http://$BIND"
  echo "it also starts by itself every time you log in."
  echo
  echo "serving commit:  $(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  echo "started:         $(systemctl --user show -p ActiveEnterTimestamp --value smt-console.service)"
  echo
  echo "The console starts DISARMED. Arm it in the browser, with a hand on the E-stop."
else
  echo "the service did not start. see:  systemctl --user status smt-console.service"
  exit 1
fi

echo
echo "If the console should survive a reboot with nobody logged in, run once:"
echo "  sudo loginctl enable-linger $USER"
