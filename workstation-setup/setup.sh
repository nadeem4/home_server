#!/usr/bin/env bash
# Turns a fresh Xubuntu install into an always-on development laptop.
# Run as your normal user: bash setup.sh   Safe to run again.
set -euo pipefail

[ "$EUID" -ne 0 ] || { echo "Run this as your normal user, not with sudo"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="${ROOT_DIR:-}"
export PATH="$HOME/.local/bin:$PATH"

[ -f "$SCRIPT_DIR/make-hostname.sh" ] \
    || { echo "Copy server-setup/make-hostname.sh next to setup.sh, then run it again"; exit 1; }

# Wait for internet (Wi-Fi can take a minute to connect).
waited=0
until getent hosts archive.ubuntu.com > /dev/null; do
    if [ "$waited" -ge 300 ]; then
        echo "No internet: plug in Ethernet or check the Wi-Fi settings"
        exit 1
    fi
    sleep 5
    waited=$((waited + 5))
done
APT=(sudo env DEBIAN_FRONTEND=noninteractive apt-get -y -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold)

# Writes stdin to a system file, only when the content differs.
write_file() {
    local content
    content="$(cat)"
    [ "$(cat "$1" 2>/dev/null)" = "$content" ] && return
    sudo mkdir -p "${1%/*}"
    printf '%s\n' "$content" | sudo tee "$1" > /dev/null
}

echo "-- packages and updates"
"${APT[@]}" update
"${APT[@]}" full-upgrade
"${APT[@]}" install curl git gh gpg nodejs npm python3 ufw unattended-upgrades docker.io docker-compose-v2 ubuntu-drivers-common
sudo usermod -aG docker "$(id -un)"
write_file "$ROOT_DIR/etc/apt/apt.conf.d/20auto-upgrades" <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
CONF
write_file "$ROOT_DIR/etc/apt/apt.conf.d/52unattended-upgrades-third-party" <<'CONF'
Unattended-Upgrade::Origins-Pattern {
    "site=packages.mozilla.org";
    "site=pkgs.tailscale.com";
};
CONF

echo "-- name, from this laptop's model and serial number"
# Only root can read the serial number.
NAME="$(sudo bash "$SCRIPT_DIR/make-hostname.sh")"
sudo hostnamectl set-hostname "$NAME"
if grep -q '^127\.0\.1\.1' "$ROOT_DIR/etc/hosts"; then
    sudo sed -i "s/^127\.0\.1\.1.*/127.0.1.1 $NAME/" "$ROOT_DIR/etc/hosts"
else
    echo "127.0.1.1 $NAME" | sudo tee -a "$ROOT_DIR/etc/hosts" > /dev/null
fi

echo "-- always on, also with the lid closed"
sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
write_file "$ROOT_DIR/etc/systemd/logind.conf.d/10-lid.conf" <<'CONF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
CONF
if command -v xfconf-query > /dev/null; then
    xfce_power() { xfconf-query -c xfce4-power-manager -p "/xfce4-power-manager/$1" -n -t "$2" -s "$3"; }
    xfce_power inactivity-on-ac uint 0
    xfce_power inactivity-on-battery uint 0
    # Otherwise Xfce takes the lid switch over from logind and the drop-in above does nothing.
    xfce_power logind-handle-lid-switch bool true
fi

threshold=/sys/class/power_supply/BAT1/charge_control_end_threshold
if [ -e "$ROOT_DIR$threshold" ]; then
    echo "-- battery: charge up to 80%"
    write_file "$ROOT_DIR/etc/tmpfiles.d/battery-charge-limit.conf" <<< "w $threshold - - - - 80"
    echo 80 | sudo tee "$ROOT_DIR$threshold" > /dev/null
else
    echo "No battery charge limit: the msi-ec driver is missing or does not support this model"
fi

echo "-- graphics driver"
sudo ubuntu-drivers install
if command -v prime-select > /dev/null && [ "$(prime-select query)" != on-demand ]; then
    sudo prime-select on-demand
fi

echo "-- uv and Claude Code"
command -v uv > /dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh
command -v claude > /dev/null || curl -fsSL https://claude.ai/install.sh | bash

echo "-- Firefox from Mozilla"
key="$ROOT_DIR/etc/apt/keyrings/packages.mozilla.org.asc"
if [ ! -f "$key" ]; then
    tmp="$(mktemp)"
    curl -fsSL -o "$tmp" https://packages.mozilla.org/apt/repo-signing-key.gpg
    gpg --show-keys --with-colons "$tmp" | grep -q '^fpr:.*:35BAA0B33E9EB396F59CA838C0BA5CE6DC6315A3:' \
        || { echo "Mozilla signing key has an unexpected fingerprint"; exit 1; }
    sudo install -D -m 644 "$tmp" "$key"
    rm "$tmp"
fi
write_file "$ROOT_DIR/etc/apt/sources.list.d/mozilla.sources" <<'CONF'
Types: deb
URIs: https://packages.mozilla.org/apt
Suites: mozilla
Components: main
Signed-By: /etc/apt/keyrings/packages.mozilla.org.asc
CONF
write_file "$ROOT_DIR/etc/apt/preferences.d/mozilla" <<'CONF'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
CONF
if command -v snap > /dev/null && snap list firefox > /dev/null 2>&1; then
    sudo snap remove firefox
fi
"${APT[@]}" update
# Ubuntu's placeholder package for the snap has a higher version number than Mozilla's.
"${APT[@]}" install --allow-downgrades firefox

echo "-- Obscura, the AI agent's browser"
obscura="$HOME/tools/obscura"
if [ ! -x "$obscura/obscura" ]; then
    tmp="$(mktemp)"
    curl -fsSL -o "$tmp" https://github.com/h4ckf0r0day/obscura/releases/download/v0.3.0/obscura-x86_64-linux.tar.gz
    echo "ec768f4ebe0148c32985e62114397a86974691e9f0364d14b24057aab4df1bdd  $tmp" | sha256sum -c -
    mkdir -p "$obscura"
    tar -xzf "$tmp" -C "$obscura"
    rm "$tmp"
fi
claude mcp get obscura > /dev/null 2>&1 \
    || claude mcp add --scope user obscura -- "$obscura/obscura" --allow-private-network mcp

echo "-- Wispr Flow"
if [ ! -e "$HOME/.local/bin/wispr-flow" ]; then
    curl -fsSL https://dl.wisprflow.com/linux/install.sh | bash \
        || echo "Wispr Flow did not install; run this script again to retry"
fi

echo "-- Tailscale and firewall: nothing comes in except over Tailscale"
command -v tailscale > /dev/null || curl -fsSL https://tailscale.com/install.sh | sh
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow in on tailscale0
sudo ufw --force enable

tailscale status > /dev/null 2>&1 || sudo tailscale up --ssh --hostname="$NAME"

echo "-- SSH keys from Windows"
copy_windows_ssh() (
    mnt="$(mktemp -d)"
    mounted=""
    trap '[ -z "$mounted" ] || sudo umount "$mnt"; rmdir "$mnt"' EXIT
    found=()
    for dev in $(sudo blkid -t TYPE=ntfs -o device); do
        sudo mount -o "ro,uid=$(id -u),gid=$(id -g),umask=077" "$dev" "$mnt" || continue
        mounted=1
        for dir in "$mnt"/Users/*/.ssh; do
            [ -d "$dir" ] && found+=("$dev ${dir#"$mnt"}")
        done
        sudo umount "$mnt"
        mounted=""
    done
    if [ "${#found[@]}" -ne 1 ]; then
        echo "No SSH keys copied: found ${#found[@]} .ssh folders on readable Windows partitions, need exactly 1"
        return
    fi
    sudo mount -o "ro,uid=$(id -u),gid=$(id -g),umask=077" "${found[0]%% *}" "$mnt"
    mounted=1
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    for file in "$mnt${found[0]#* }"/*; do
        target="$HOME/.ssh/${file##*/}"
        if [ -f "$file" ] && [ ! -e "$target" ]; then
            install -m 600 "$file" "$target"
        fi
    done
)
copy_windows_ssh

echo "-- sign-ins"
gh auth status > /dev/null 2>&1 || gh auth login
setting() { [ ! -f "$SCRIPT_DIR/workstation.env" ] || sed -n "s/^$1=//p" "$SCRIPT_DIR/workstation.env" | tr -d '\r"'; }
repo="$(setting CLAUDE_SETUP_REPO)"
if [ -n "$repo" ]; then
    clone="$HOME/projects/${repo##*/}"
    [ -d "$clone/.git" ] || gh repo clone "$repo" "$clone"
    (cd "$clone" && python3 scripts/install.py --dest "$HOME/.claude")
fi
for repo in $(setting CLONE_REPOS); do
    clone="$HOME/projects/${repo##*/}"
    [ -d "$clone/.git" ] || gh repo clone "$repo" "$clone" || echo "Could not clone $repo"
done

cat <<'DONE'

Done. Left for you:
  1. sudo reboot
  2. If you were asked to set a Secure Boot (MOK) password, the next boot shows a blue screen
     once: choose "Enroll MOK" and type that password.
  3. claude                 sign in to Claude Code
  4. wispr-flow             sign in to Wispr Flow
DONE
