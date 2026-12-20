#!/usr/bin/env bash
#
# wave-zima-setup.sh
# Unattended setup of Hanwha WAVE Server on a ZimaBoard 2 running Ubuntu,
# with a SATA drive for recordings.
#
# Usage (once, on a fresh Ubuntu install):
#     sudo bash wave-zima-setup.sh
#
# What it does:
#   1. Installs all OS updates and turns on automatic security updates
#   2. Server basics: SSH server, time sync, no sleep/suspend, capped
#      system logs, optional hostname and timezone
#   3. Partitions and formats the storage drive (only if it is blank)
#   4. Mounts it at /media/wave and adds it to /etc/fstab
#   5. Downloads and installs WAVE Server
#   6. Reboots once at the end if the updates need it
#
# Progress is written to /var/log/wave-zima-setup.log
# Running it again is safe: finished steps are skipped.

set -euo pipefail

# ----------------------------------------------------------------------------
# Settings - change these here, or pass them on the command line, e.g.
#     sudo WIPE_DISK=1 bash wave-zima-setup.sh
# ----------------------------------------------------------------------------

# WAVE Server package to install.
WAVE_DEB_URL="${WAVE_DEB_URL:-https://updates.wavevms.com/hanwha/42921/linux/wave-server-6.1.2.42921-linux_x64.deb}"

# Storage drive and where it is mounted.
DISK="${DISK:-/dev/sda}"
MOUNT_POINT="${MOUNT_POINT:-/media/wave}"

# 0 = only format the drive if it is blank (safe default).
# 1 = erase whatever is on the drive and format it.
WIPE_DISK="${WIPE_DISK:-0}"

# 1 = keep installing security updates automatically after setup
#     (downloads in the background, never reboots by itself).
# 0 = no automatic updates, e.g. to save mobile data.
AUTO_SECURITY_UPDATES="${AUTO_SECURITY_UPDATES:-1}"

# 1 = install the SSH server so the box can be managed remotely.
INSTALL_SSH="${INSTALL_SSH:-1}"

# Optional. Leave empty to keep what Ubuntu already has.
#   NEW_HOSTNAME=wave-site01
#   TIMEZONE=Australia/Sydney
NEW_HOSTNAME="${NEW_HOSTNAME:-}"
TIMEZONE="${TIMEZONE:-}"

# 1 = reboot at the end if the updates need it (new kernel etc).
REBOOT_IF_NEEDED="${REBOOT_IF_NEEDED:-1}"

# ----------------------------------------------------------------------------
# Internals
# ----------------------------------------------------------------------------

LOG_FILE=/var/log/wave-zima-setup.log
export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
          -o DPkg::Lock::Timeout=600)

log()  { echo "[$(date '+%F %T')] $*"; }
fail() { log "ERROR: $*"; exit 1; }

if [[ $EUID -ne 0 ]]; then
    echo "Run this as root: sudo bash $0" >&2
    exit 1
fi

exec > >(tee -a "$LOG_FILE") 2>&1
trap 'log "ERROR: stopped at line $LINENO. Fix the cause and run the script again."' ERR

wait_for_network() {
    local host=$1 tries=60
    log "Waiting for network ($host)"
    until getent hosts "$host" >/dev/null 2>&1; do
        tries=$((tries - 1))
        [[ $tries -gt 0 ]] || fail "No network after 5 minutes (could not resolve $host)"
        sleep 5
    done
}

# Run apt-get, retrying while Ubuntu's own background updater holds the lock
# (common in the first minutes after a fresh install boots).
apt_get() {
    local tries=30
    until apt-get "${APT_OPTS[@]}" "$@"; do
        tries=$((tries - 1))
        [[ $tries -gt 0 ]] || fail "apt-get $1 kept failing - see the messages above"
        log "apt-get $1 failed (probably busy) - retrying in 20 s"
        sleep 20
    done
}

# ----------------------------------------------------------------------------
# 1. OS updates
# ----------------------------------------------------------------------------
update_os() {
    log "--- OS updates ---"
    wait_for_network archive.ubuntu.com
    apt_get update
    apt_get full-upgrade
    apt_get install wget parted unattended-upgrades
    apt_get autoremove

    if [[ "$AUTO_SECURITY_UPDATES" == "1" ]]; then
        log "Turning on automatic security updates"
        cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF2'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF2
    else
        log "Turning off automatic updates"
        cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF2'
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
EOF2
    fi
}

# ----------------------------------------------------------------------------
# 2. Server basics
# ----------------------------------------------------------------------------
server_basics() {
    log "--- Server basics ---"

    if [[ "$INSTALL_SSH" == "1" ]]; then
        apt_get install openssh-server
        systemctl enable --now ssh >/dev/null 2>&1 || systemctl enable --now ssh.socket
        systemctl is-active --quiet ssh || systemctl is-active --quiet ssh.socket || fail "SSH server did not start. See: journalctl -u ssh"
        log "SSH server is running"
    fi

    # Correct time matters for recordings.
    timedatectl set-ntp true || log "Could not enable time sync - check manually with: timedatectl"
    if [[ -n "$TIMEZONE" ]]; then
        timedatectl set-timezone "$TIMEZONE"
        log "Timezone set to $TIMEZONE"
    fi

    if [[ -n "$NEW_HOSTNAME" && "$(hostname)" != "$NEW_HOSTNAME" ]]; then
        hostnamectl set-hostname "$NEW_HOSTNAME"
        if grep -q '^127\.0\.1\.1' /etc/hosts; then
            sed -i "s/^127\.0\.1\.1.*/127.0.1.1 $NEW_HOSTNAME/" /etc/hosts
        else
            echo "127.0.1.1 $NEW_HOSTNAME" >> /etc/hosts
        fi
        log "Hostname set to $NEW_HOSTNAME"
    fi

    # A recorder must never go to sleep (matters on Ubuntu Desktop installs).
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1 || true

    # Keep system logs from filling the small internal drive.
    mkdir -p /etc/systemd/journald.conf.d
    printf '[Journal]\nSystemMaxUse=200M\n' > /etc/systemd/journald.conf.d/wave-setup.conf
    systemctl restart systemd-journald || true
}

# ----------------------------------------------------------------------------
# 3 + 4. Storage drive
# ----------------------------------------------------------------------------
setup_disk() {
    log "--- Storage drive ---"

    if findmnt -n "$MOUNT_POINT" >/dev/null; then
        log "$MOUNT_POINT is already mounted - leaving the drive alone"
        return
    fi

    [[ -b "$DISK" ]] || { lsblk; fail "$DISK not found. Check the drive is connected, or set DISK= to the right one."; }

    # First partition: /dev/sda -> /dev/sda1, /dev/nvme0n1 -> /dev/nvme0n1p1
    local part="${DISK}1"
    [[ "$DISK" =~ [0-9]$ ]] && part="${DISK}p1"

    # Never touch a drive that is in use by the system.
    if lsblk -n -o MOUNTPOINTS "$DISK" | grep -q '[^[:space:]]'; then
        lsblk "$DISK"
        fail "$DISK (or a partition on it) is mounted and in use - refusing to format it. Is the OS installed on this drive?"
    fi

    local has_data=0
    if [[ -n "$(lsblk -n -o FSTYPE "$DISK" | tr -d '[:space:]')" ]] || \
       [[ "$(lsblk -n -o NAME "$DISK" | wc -l)" -gt 1 ]]; then
        has_data=1
    fi

    if [[ $has_data -eq 1 && "$WIPE_DISK" != "1" ]]; then
        if [[ "$(lsblk -n -o FSTYPE "$part" 2>/dev/null | tr -d '[:space:]')" == "ext4" ]]; then
            log "$part already has an ext4 filesystem - using it as it is (not formatting)"
        else
            lsblk "$DISK"
            fail "$DISK is not blank. To erase it, run: sudo WIPE_DISK=1 bash $0"
        fi
    else
        log "Partitioning and formatting $DISK"
        wipefs -a "$DISK"
        parted -s "$DISK" mklabel gpt mkpart primary ext4 0% 100%
        partprobe "$DISK" || true
        udevadm settle
        [[ -b "$part" ]] || fail "$part did not appear after partitioning"
        mkfs.ext4 -F -m 0 -L wave "$part"
        udevadm settle
    fi

    local uuid
    uuid=$(blkid -s UUID -o value "$part")
    [[ -n "$uuid" ]] || fail "Could not read the UUID of $part"

    mkdir -p "$MOUNT_POINT"
    if ! grep -Eq "^[^#]\S*\s+${MOUNT_POINT}\s" /etc/fstab; then
        echo "UUID=$uuid $MOUNT_POINT ext4 defaults,noatime,nofail 0 2" >> /etc/fstab
    fi
    systemctl daemon-reload
    mount "$MOUNT_POINT"
    findmnt -n "$MOUNT_POINT" >/dev/null || fail "$MOUNT_POINT did not mount"
    log "Drive mounted: $(df -h --output=size,avail "$MOUNT_POINT" | tail -1)"
}

# ----------------------------------------------------------------------------
# 5. WAVE Server
# ----------------------------------------------------------------------------
install_wave() {
    log "--- WAVE Server ---"
    local deb="/tmp/${WAVE_DEB_URL##*/}"
    wait_for_network "$(echo "$WAVE_DEB_URL" | awk -F/ '{print $3}')"

    log "Downloading $WAVE_DEB_URL"
    wget --tries=5 --waitretry=10 -nv -O "$deb" "$WAVE_DEB_URL"

    local pkg ver
    pkg=$(dpkg-deb -f "$deb" Package)
    ver=$(dpkg-deb -f "$deb" Version)
    if [[ "$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)" == "$ver" ]]; then
        log "$pkg $ver is already installed"
    else
        log "Installing $pkg $ver"
        apt_get install "$deb"
    fi
    rm -f "$deb"
}

# ----------------------------------------------------------------------------

log "===== WAVE setup for ZimaBoard 2 ====="
update_os
server_basics
setup_disk
install_wave

log "===== Setup complete ====="
log "Storage : $MOUNT_POINT"
[[ "$INSTALL_SSH" == "1" ]] && log "SSH     : ssh $(logname 2>/dev/null || echo '<user>')@$(hostname -I | awk '{print $1}')"
log "WAVE    : connect with the WAVE client to https://$(hostname -I | awk '{print $1}'):7001"
log "Then check Server Settings > Storage Management uses $MOUNT_POINT"

if [[ -f /var/run/reboot-required ]]; then
    if [[ "$REBOOT_IF_NEEDED" == "1" ]]; then
        log "The updates need a reboot - rebooting now."
        sleep 3
        systemctl reboot
    else
        log "The updates need a reboot - reboot when convenient."
    fi
fi
