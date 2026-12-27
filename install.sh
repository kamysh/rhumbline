#!/bin/sh
set -eu

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) system=x86_64-linux ;;
  Linux-aarch64|Linux-arm64) system=aarch64-linux ;;
  Darwin-x86_64) system=x86_64-darwin ;;
  Darwin-arm64) system=aarch64-darwin ;;
  *) echo "Rhumbline requires Linux or macOS (x86-64 or ARM64)." >&2; exit 1 ;;
esac

fail() { echo "$*" >&2; exit 1; }
[ "$(id -u)" != 0 ] || fail "Run as your login user without sudo."
claude=$(command -v claude) || fail "Install Claude Code and sign in first."
case "$claude" in /*) ;; *) fail "Claude must be on PATH as an executable." ;; esac
workdir=$(cd "${RHUMBLINE_WORKDIR:-$HOME}" && pwd -P)
service_path="${claude%/*}:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/run/current-system/sw/bin"
case "$service_path$workdir" in
  *'
'*) fail "Paths containing newlines are unsupported." ;;
esac
case "$system" in
  *-linux) systemctl --user show-environment >/dev/null || fail "A running systemd user manager is required." ;;
esac

base=https://github.com/kamysh/rhumbline/releases/latest/download
archive=rhumbline-$system.tar.gz
bin=$HOME/.local/bin
mkdir -p "$bin"
tmp=$(mktemp -d "$bin/.rhumbline.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
curl -fsSL "$base/$archive" -o "$archive"
curl -fsSL "$base/SHA256SUMS" -o SHA256SUMS
awk -v name="$archive" '$2 == name {print}' SHA256SUMS > checksum
if command -v sha256sum >/dev/null; then
  sha256sum -c checksum
else
  shasum -a 256 -c checksum
fi
tar -xzf "$archive" rhumbline
chmod 755 rhumbline
mv -f rhumbline "$bin/rhumbline"

case "$system" in
  *-linux)
    units=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
    mkdir -p "$units"
    # Escape quoted unit values and literal systemd specifiers.
    escape_unit() { printf '%s' "$1" | sed 's/[\\"]/\\&/g; s/%/%%/g'; }
    cat > "$units/rhumbline.service" <<UNIT
[Unit]
Description=Rhumbline Claude Code bridge

[Service]
ExecStart=%h/.local/bin/rhumbline
WorkingDirectory=$(printf '%s' "$workdir" | sed 's/%/%%/g')
Environment="PATH=$(escape_unit "$service_path")"
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
UNIT
    systemctl --user daemon-reload
    systemctl --user enable rhumbline.service
    systemctl --user restart rhumbline.service
    sleep 1
    systemctl --user is-active --quiet rhumbline.service ||
      fail "Startup failed. Check journalctl --user -u rhumbline.service"
    ;;
  *-darwin)
    label=com.github.kamysh.rhumbline
    domain=gui/$(id -u)
    plist=$HOME/Library/LaunchAgents/$label.plist
    log=$HOME/Library/Logs/rhumbline.log
    mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
    plutil -create xml1 agent.plist
    plutil -insert Label -string "$label" agent.plist
    plutil -insert ProgramArguments -array agent.plist
    plutil -insert ProgramArguments.0 -string "$bin/rhumbline" agent.plist
    plutil -insert WorkingDirectory -string "$workdir" agent.plist
    plutil -insert EnvironmentVariables -dictionary agent.plist
    plutil -insert EnvironmentVariables.PATH -string "$service_path" agent.plist
    plutil -insert StandardErrorPath -string "$log" agent.plist
    plutil -insert StandardOutPath -string "$log" agent.plist
    plutil -insert KeepAlive -bool true agent.plist
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
      launchctl bootout "$domain/$label"
    fi
    mv agent.plist "$plist"
    launchctl enable "$domain/$label"
    launchctl bootstrap "$domain" "$plist"
    sleep 1
    launchctl print "$domain/$label" | grep -q 'state = running' ||
      fail "Startup failed. Check $log"
    ;;
esac
echo "Rhumbline is running and will start at login. Working directory: $workdir"
