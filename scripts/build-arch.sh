#!/usr/bin/env bash
# Build an Arch Linux ARM (aarch64) image for the Xiaomi Pad 6 (xiaomi-pipa).
#
# Arch Linux ARM has no support for this tablet, so the device-specific parts
# are taken from a postmarketOS image built by pmbootstrap for the same device:
#   - the whole EFI system partition (systemd-boot, kernel, device tree)
#   - the kernel modules (/usr/lib/modules/<version>)
#   - device firmware, ALSA UCM audio config and libinput quirks
# Everything else is a stock Arch Linux ARM rootfs, with its own initramfs
# built by mkinitcpio and a systemd-boot entry that points to it.
#
# The result has the same layout as the postmarketOS image (GPT with 4096-byte
# sectors, FAT32 ESP + ext4 root), so it is flashed the same way.
#
# Usage: sudo scripts/build-arch.sh <postmarketOS image> <output image> [settings]
#   settings: optional settings file, see arch-pipa.conf in the repository root
#
# Needs (Ubuntu): libarchive-tools qemu-user-static binfmt-support android-sdk-libsparse-utils
#                 arch-install-scripts dosfstools e2fsprogs util-linux curl

set -euo pipefail

USAGE="usage: $0 <postmarketOS image> <output image> [settings file]"
PMOS_IMG=${1:?$USAGE}
OUT_IMG=${2:?$USAGE}
CONFIG=${3:-}

# Defaults; the settings file overrides them
IMG_SIZE="6G"
HOSTNAME="pipa"
TIMEZONE="UTC"
LOCALE="en_US.UTF-8"
KEYMAP="us"
PACKAGES=""
SERVICES=""
USERNAME=""
PASSWORD=""
USER_GROUPS="wheel audio video input"
ROOT_PASSWORD=""
REMOVE_ALARM_USER="no"
CUSTOMIZE_SCRIPT=""
if [ -n "$CONFIG" ]; then
	[ -f "$CONFIG" ] || { echo "ERROR: settings file not found: $CONFIG" >&2; exit 1; }
	# shellcheck disable=SC1090
	. "$CONFIG"
	CONFIG_DIR=$(cd "$(dirname "$CONFIG")" && pwd)
	if [ -n "$CUSTOMIZE_SCRIPT" ] && [ "${CUSTOMIZE_SCRIPT#/}" = "$CUSTOMIZE_SCRIPT" ]; then
		CUSTOMIZE_SCRIPT="$CONFIG_DIR/$CUSTOMIZE_SCRIPT"
	fi
fi
SIZE=$IMG_SIZE

ALARM_URL=http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
CACHE=/var/cache/arch-pipa

log() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root (sudo)"
[ -f "$PMOS_IMG" ] || die "postmarketOS image not found: $PMOS_IMG"
if [ -n "$USERNAME" ] && [ -z "$PASSWORD" ]; then
	die "USERNAME is set but PASSWORD is empty: the user could not log in"
fi
if [ -n "$CUSTOMIZE_SCRIPT" ] && [ ! -f "$CUSTOMIZE_SCRIPT" ]; then
	die "customize script not found: $CUSTOMIZE_SCRIPT"
fi
[ -n "$CONFIG" ] && log "Settings: $CONFIG (size $IMG_SIZE, user ${USERNAME:-none}, packages: ${PACKAGES:-none})"

WORK=$(mktemp -d /var/tmp/arch-pipa.XXXXXX)
PMOS_RAW=""
ARCH_RAW=""
cleanup() {
	set +e
	# gpg-agent started by pacman-key keeps the rootfs busy
	[ -d "$WORK/root/etc/pacman.d/gnupg" ] && \
		chroot "$WORK/root" gpgconf --homedir /etc/pacman.d/gnupg --kill all 2>/dev/null
	for m in "$WORK/root/boot" "$WORK/root" "$WORK/pmos_boot" "$WORK/pmos_root"; do
		mountpoint -q "$m" && umount -R "$m"
	done
	# Detach every loop device backed by the two images
	for img in "$PMOS_RAW" "$ARCH_RAW"; do
		[ -n "$img" ] && [ -e "$img" ] && losetup -j "$img" | cut -d: -f1 | xargs -r -n1 losetup -d
	done
	rm -rf "$WORK"
}
trap cleanup EXIT

# The tablet's storage uses 4096-byte sectors, and so do the partition tables
# of the pmOS image and of our image. We don't rely on the kernel finding the
# partitions (losetup -P); instead:
#   - attach the whole image as a loop device with 4096-byte sectors,
#     so sfdisk reads/writes the partition table in 4K units
#   - attach each partition as its own loop device at its byte offset
SECTOR=4096
# whole_loop <image> [extra losetup options]: loop device with 4K sectors
whole_loop() {
	local img=$1 dev
	shift
	dev=$(losetup -b $SECTOR -f --show "$@" "$img")
	if [ "$(blockdev --getss "$dev")" != "$SECTOR" ]; then
		losetup -d "$dev"
		die "could not attach $img with $SECTOR-byte sectors"
	fi
	echo "$dev"
}
# part_loop <image> <partition number> [extra losetup options]
part_loop() {
	local img=$1 n=$2 whole start size
	shift 2
	whole=$(whole_loop "$img" -r)
	read -r start size < <(sfdisk -q -d "$whole" | \
		awk -F'[=,]' -v n="$n" '/: start=/ { if (++i == n) { gsub(/ /, "", $2); gsub(/ /, "", $4); print $2, $4 } }')
	losetup -d "$whole"
	[ -n "${start:-}" ] && [ -n "${size:-}" ] || die "partition $n not found in $img"
	losetup -f --show -o $((start * SECTOR)) --sizelimit $((size * SECTOR)) "$@" "$img"
}
# Android sparse images (made by img2simg) start with magic 0xed26ff3a
is_sparse() { [ "$(head -c4 "$1" | od -An -tx4 | tr -d ' ')" = "ed26ff3a" ]; }

# --- qemu binfmt -------------------------------------------------------------
# pmbootstrap registers its own qemu-aarch64 handler (interpreter path inside
# its chroots, no 'F' flag), which cannot run binaries inside a foreign chroot.
# Replace it with Ubuntu's qemu-user-static handler, which has the 'F' flag.
log "Setting up qemu-aarch64 binfmt"
if [ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ] && \
	! grep -q '^flags:.*F' /proc/sys/fs/binfmt_misc/qemu-aarch64; then
	echo -1 > /proc/sys/fs/binfmt_misc/qemu-aarch64
fi
systemctl restart systemd-binfmt || true
if ! grep -q '^flags:.*F' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null; then
	update-binfmts --enable qemu-aarch64 2>/dev/null || true
fi
grep -q '^flags:.*F' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null || \
	die "qemu-aarch64 binfmt with 'F' flag not registered (is qemu-user-static installed?)"

# --- open the postmarketOS image --------------------------------------------
log "Mounting postmarketOS image $PMOS_IMG"
# pmbootstrap exports this device's image in Android sparse format
if is_sparse "$PMOS_IMG"; then
	log "Converting sparse image to raw"
	PMOS_RAW="$WORK/pmos-raw.img"
	simg2img "$PMOS_IMG" "$PMOS_RAW"
else
	PMOS_RAW="$PMOS_IMG"
fi
log "postmarketOS partition table:"
W=$(whole_loop "$PMOS_RAW" -r); sfdisk -q -l "$W"; losetup -d "$W"
PMOS_BOOT_DEV=$(part_loop "$PMOS_RAW" 1 -r)
PMOS_ROOT_DEV=$(part_loop "$PMOS_RAW" 2 -r)
mkdir -p "$WORK/pmos_boot" "$WORK/pmos_root"
mount -o ro "$PMOS_BOOT_DEV" "$WORK/pmos_boot"
mount -o ro "$PMOS_ROOT_DEV" "$WORK/pmos_root"

log "postmarketOS boot partition:"
(cd "$WORK/pmos_boot" && find . -maxdepth 3 | sort)

KVERS=$(ls "$WORK/pmos_root/usr/lib/modules")
[ "$(echo "$KVERS" | wc -l)" = 1 ] || die "expected one kernel in pmOS image, found: $KVERS"
KVER=$KVERS
log "Kernel version: $KVER"

PMOS_ENTRY=$(find "$WORK/pmos_boot/loader/entries" -name '*.conf' 2>/dev/null | sort | head -1)
[ -n "$PMOS_ENTRY" ] || die "no systemd-boot entry in pmOS boot partition (layout changed?)"
log "Using pmOS boot entry $(basename "$PMOS_ENTRY"):"
cat "$PMOS_ENTRY"
entry_field() { awk -v k="$1" '$1 == k { $1 = ""; sub(/^ +/, ""); print }' "$PMOS_ENTRY"; }
E_LINUX=$(entry_field linux | head -1)
E_DTB=$(entry_field devicetree | head -1)
E_INITRDS=$(entry_field initrd)
# Keep the kernel options except the postmarketOS / root specific ones
E_OPTIONS=$(entry_field options | tr ' ' '\n' | \
	grep -v -E '^(pmos_|root=|rootfstype=|rootflags=|init=)' | grep -v '^$' | tr '\n' ' ' || true)
[ -n "$E_LINUX" ] || die "pmOS boot entry has no 'linux' line"

# --- Arch Linux ARM tarball ---------------------------------------------------
mkdir -p "$CACHE"
TARBALL="$CACHE/ArchLinuxARM-aarch64-latest.tar.gz"
log "Downloading Arch Linux ARM rootfs (only if changed)"
if [ -f "$TARBALL" ]; then
	curl -fL -z "$TARBALL" -o "$TARBALL" "$ALARM_URL"
else
	curl -fL -o "$TARBALL" "$ALARM_URL"
fi
curl -fsSL -o "$TARBALL.md5" "$ALARM_URL.md5"
(cd "$CACHE" && md5sum -c "$(basename "$TARBALL").md5") || die "tarball checksum mismatch"

# --- create the image ---------------------------------------------------------
log "Creating $SIZE image"
ARCH_RAW="$WORK/arch-raw.img"
truncate -s "$SIZE" "$ARCH_RAW"
W=$(whole_loop "$ARCH_RAW")
sfdisk -q "$W" <<EOF
label: gpt
size=512MiB, type=uefi, name=arch_boot
type=linux, name=arch_root
EOF
sfdisk -q -l "$W"
losetup -d "$W"
BOOT_DEV=$(part_loop "$ARCH_RAW" 1)
ROOT_DEV=$(part_loop "$ARCH_RAW" 2)
mkfs.vfat -F 32 -S $SECTOR -s 1 -n ARCH_BOOT "$BOOT_DEV" >/dev/null
mkfs.ext4 -q -F -L arch_root "$ROOT_DEV"
ESP_UUID=$(blkid -s UUID -o value "$BOOT_DEV")
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_DEV")

R="$WORK/root"
mkdir -p "$R"
mount "$ROOT_DEV" "$R"

log "Extracting Arch Linux ARM rootfs"
bsdtar -xpf "$TARBALL" -C "$R"

# --- set up Arch inside the chroot ---------------------------------------------
in_chroot() { arch-chroot "$R" /bin/bash -euo pipefail -c "$1"; }

# pacman's download sandbox (Landlock) does not work under qemu-user
PACMAN_OPTS="--noconfirm"
if in_chroot "pacman -S --help" 2>/dev/null | grep -q -- '--disable-sandbox'; then
	PACMAN_OPTS="$PACMAN_OPTS --disable-sandbox"
fi

log "Initialising pacman keyring"
in_chroot "pacman-key --init && pacman-key --populate archlinuxarm"

log "Replacing the generic Arch Linux ARM kernel with the pipa kernel"
# Remove only the kernel package; keep mkinitcpio and firmware it pulled in
in_chroot "pacman -Rdd $PACMAN_OPTS linux-aarch64 || true"
rm -rf "$R/boot"/*

log "Updating system and installing packages"
# Audio: pipewire, pipewire-pulse and wireplumber, listed explicitly so pacman
# doesn't pick pulseaudio for Plasma's sound applet. rtkit gives PipeWire
# realtime priority. NOT pipewire-alsa: it points ALSA's "default" device at
# PipeWire, and the Pad 6's UCM config uses the mixer "default:<card>" to reach
# the real sound card. With pipewire-alsa that fails, and WirePlumber falls
# back to the "Pro Audio" profile, which doesn't route sound to the speakers.
in_chroot "pacman -Syu $PACMAN_OPTS --needed mkinitcpio linux-firmware networkmanager sudo alsa-ucm-conf \
	alsa-utils pipewire pipewire-pulse wireplumber rtkit \
	cloud-guest-utils tuned tuned-ppd libnotify $PACKAGES"
if in_chroot "pacman -Q pipewire-alsa" >/dev/null 2>&1; then
	in_chroot "pacman -Rdd $PACMAN_OPTS pipewire-alsa"
fi

# The pipa kernel is built without Landlock, which pacman's download sandbox
# needs ("restricting filesystem access failed"). Turn the sandbox off.
if ! grep -q '^DisableSandbox' "$R/etc/pacman.conf"; then
	sed -i '/^\[options\]/a DisableSandbox' "$R/etc/pacman.conf"
fi

# ESP goes on /boot from here on
mount "$BOOT_DEV" "$R/boot"

log "Copying kernel modules, firmware and device config from postmarketOS"
mkdir -p "$R/usr/lib/modules"
cp -a "$WORK/pmos_root/usr/lib/modules/$KVER" "$R/usr/lib/modules/"
# -n: keep Arch's own copy where both have a file (those stay pacman-owned)
mkdir -p "$R/usr/lib/firmware"
for d in usr/lib/firmware lib/firmware; do
	if [ -d "$WORK/pmos_root/$d" ] && [ ! -L "$WORK/pmos_root/$d" ]; then
		cp -an "$WORK/pmos_root/$d/." "$R/usr/lib/firmware/"
	fi
done
for p in usr/share/alsa/ucm2/Xiaomi usr/share/alsa/ucm2/conf.d/sm8250 \
	usr/share/libinput/local-overrides.quirks usr/share/qcom/sm8250/Xiaomi; do
	if [ -e "$WORK/pmos_root/$p" ]; then
		mkdir -p "$R/$(dirname "$p")"
		cp -an "$WORK/pmos_root/$p" "$R/$(dirname "$p")/"
	fi
done
in_chroot "depmod -a $KVER"

# Factory MAC addresses. The QCA6390 gets its Wi-Fi and Bluetooth addresses
# from the Android bootloader, which U-Boot replaces, so Wi-Fi makes up a
# random MAC every boot and Bluetooth stays "unconfigured" (invisible to
# BlueZ/Plasma). The real addresses are on the persist partition:
#   wlan/wlan_mac.bin      text, "wlan0=2CFE4F......"
#   bluetooth/.bt_nv.bin   6 raw bytes, in address order
# pipa-macaddr reads them early at boot (mounting persist read-only and
# unmounting it again) and leaves them in /run/pipa-mac for NetworkManager and
# pipa-bt-addr. Without them, stable generated addresses are used instead.
mkdir -p "$R/usr/local/bin"
cat > "$R/usr/local/bin/pipa-macaddr" <<'MAC'
#!/bin/sh
OUT=/run/pipa-mac
mkdir -p "$OUT"
dev=/dev/disk/by-partlabel/persist
i=0
while [ ! -e "$dev" ] && [ $i -lt 10 ]; do sleep 1; i=$((i + 1)); done
[ -e "$dev" ] || exit 0
mnt=$(mktemp -d)
# ro,noload: never write to persist, not even a journal replay
mount -t ext4 -o ro,noload,nosuid,nodev,noexec "$dev" "$mnt" || { rmdir "$mnt"; exit 0; }
wlan=$(sed -n 's/^wlan0=\([0-9A-Fa-f]\{12\}\).*/\1/p' "$mnt/wlan/wlan_mac.bin" 2>/dev/null | head -1)
bt=$(od -An -tx1 -N6 "$mnt/bluetooth/.bt_nv.bin" 2>/dev/null | tr -d ' \n')
umount "$mnt"; rmdir "$mnt"

fmt() { echo "$1" | tr 'a-f' 'A-F' | sed 's/\(..\)/\1:/g; s/:$//'; }
valid() { [ ${#1} -eq 12 ] && [ "$1" != 000000000000 ] && [ "$1" != ffffffffffff ] && [ "$1" != FFFFFFFFFFFF ]; }

if valid "$wlan"; then
	fmt "$wlan" > "$OUT/wlan"
	mkdir -p /run/NetworkManager/conf.d
	printf '[connection]\nwifi.cloned-mac-address=%s\n' "$(cat "$OUT/wlan")" \
		> /run/NetworkManager/conf.d/60-pipa-factory-mac.conf
fi
if valid "$bt"; then
	fmt "$bt" > "$OUT/bt"
fi
exit 0
MAC
chmod 755 "$R/usr/local/bin/pipa-macaddr"
cat > "$R/etc/systemd/system/pipa-macaddr.service" <<'MAC'
[Unit]
Description=Read the Xiaomi Pad 6 factory Wi-Fi and Bluetooth addresses
DefaultDependencies=no
After=local-fs.target systemd-udev-settle.service
Before=NetworkManager.service pipa-bt-addr.service bluetooth.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/pipa-macaddr

[Install]
WantedBy=multi-user.target
MAC
in_chroot "systemctl enable pipa-macaddr.service"

cat > "$R/usr/local/bin/pipa-bt-addr" <<'BT'
#!/bin/sh
# Wait for the UART Bluetooth chip (hci_uart loads a few seconds into boot).
i=0
while [ ! -e /sys/class/bluetooth/hci0 ] && [ $i -lt 30 ]; do
	sleep 1; i=$((i + 1))
done
[ -e /sys/class/bluetooth/hci0 ] || exit 0
# Factory address from persist (pipa-macaddr), else one derived from the
# machine ID
addr=$(cat /run/pipa-mac/bt 2>/dev/null) ||
	addr=$(sha256sum /etc/machine-id | sed 's/^\(..\)\(..\)\(..\)\(..\)\(..\).*/02:\1:\2:\3:\4:\5/')
# hci0 appears before the chip has loaded its firmware; until then the
# command fails with "Invalid Index" (btmgmt still exits 0). Retry.
i=0
while [ $i -lt 30 ]; do
	out=$(btmgmt --index 0 public-addr "$addr" 2>&1)
	case "$out" in
	*[Ff]ail*|*Invalid*|*[Rr]eject*) sleep 1; i=$((i + 1)) ;;
	*) exit 0 ;;
	esac
done
echo "Could not set Bluetooth address: $out" >&2
exit 0
BT
chmod 755 "$R/usr/local/bin/pipa-bt-addr"
cat > "$R/etc/systemd/system/pipa-bt-addr.service" <<'BT'
[Unit]
Description=Set Bluetooth address for the Xiaomi Pad 6
After=systemd-modules-load.service pipa-macaddr.service
Before=bluetooth.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/pipa-bt-addr
TimeoutStartSec=60

[Install]
WantedBy=multi-user.target
BT
in_chroot "systemctl enable pipa-bt-addr.service"

# Grow the root partition and filesystem to fill userdata on first boot. The
# image is only IMG_SIZE big; userdata is 100+ GB.
cat > "$R/usr/local/bin/pipa-growroot" <<'GROW'
#!/bin/sh
set -e
root=$(findmnt -no SOURCE /)
disk=/dev/$(lsblk -no PKNAME "$root")
part=$(cat "/sys/class/block/$(basename "$root")/partition")
# growpart exits 1 when there is nothing to grow
growpart "$disk" "$part" || true
partx -u "$disk" || true
resize2fs "$root"
touch /var/lib/pipa-growroot-done
GROW
chmod 755 "$R/usr/local/bin/pipa-growroot"
cat > "$R/etc/systemd/system/pipa-growroot.service" <<'GROW'
[Unit]
Description=Grow the root filesystem to fill userdata
ConditionPathExists=!/var/lib/pipa-growroot-done
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/pipa-growroot

[Install]
WantedBy=multi-user.target
GROW
in_chroot "systemctl enable pipa-growroot.service"

# Clock. The PMIC's RTC can't be set from Linux (Android stores the real time
# as an offset elsewhere), so it reads 1972, but it keeps counting while the
# tablet is off. Do the same as Android: save the difference to the real time
# once network time is synced, and add it to the RTC at boot. The tablet then
# has the right time from early boot, even without a network.
cat > "$R/usr/local/bin/pipa-rtc" <<'RTC'
#!/bin/sh
F=/var/lib/pipa-rtc/offset
RTC=/sys/class/rtc/rtc0/since_epoch
# rtc-pm8xxx is a module; wait for it (kernels with RTC_HCTOSYS set the clock
# to 1972 when it loads, so this must run after that)
i=0
while [ ! -r "$RTC" ] && [ $i -lt 15 ]; do sleep 1; i=$((i + 1)); done
[ -r "$RTC" ] || exit 0
case "$1" in
restore)
	[ -r "$F" ] || exit 0
	t=$(( $(cat "$RTC") + $(cat "$F") ))
	# Never go back before the time systemd restored (last shutdown): that
	# would mean the RTC was reset, e.g. after a fully drained battery
	[ "$t" -ge "$(date +%s)" ] || exit 0
	date -u -s "@$t" >/dev/null
	;;
save)
	# Only trust the system time once network time has synced
	[ -e /run/systemd/timesync/synchronized ] || exit 0
	mkdir -p "${F%/*}"
	echo $(( $(date +%s) - $(cat "$RTC") )) > "$F.new" && mv "$F.new" "$F"
	;;
esac
exit 0
RTC
chmod 755 "$R/usr/local/bin/pipa-rtc"
cat > "$R/etc/systemd/system/pipa-rtc.service" <<'RTC'
[Unit]
Description=Set the clock from the RTC and its saved offset
DefaultDependencies=no
After=local-fs.target
Before=time-set.target shutdown.target systemd-timesyncd.service
Wants=time-set.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/pipa-rtc restore
ExecStop=/usr/local/bin/pipa-rtc save

[Install]
WantedBy=sysinit.target
RTC
# Save the offset as soon as network time has synced, not only at shutdown
cat > "$R/etc/systemd/system/pipa-rtc-save.path" <<'RTC'
[Unit]
Description=Save the RTC offset once network time is synced

[Path]
PathExists=/run/systemd/timesync/synchronized

[Install]
WantedBy=multi-user.target
RTC
cat > "$R/etc/systemd/system/pipa-rtc-save.service" <<'RTC'
[Unit]
Description=Save the RTC offset

[Service]
Type=oneshot
# Stay "active", or the PathExists= unit would start it again and again
RemainAfterExit=yes
ExecStart=/usr/local/bin/pipa-rtc save
RTC
in_chroot "systemctl enable pipa-rtc.service pipa-rtc-save.path systemd-timesyncd.service"

# Power profiles (Plasma's battery applet): tuned-ppd offers the
# power-profiles-daemon interface. This SoC has no platform profiles, so the
# profiles set the CPU governor; power saver also caps the big cores.
for prof in powersave balanced performance; do
	mkdir -p "$R/etc/tuned/profiles/pipa-$prof"
done
cat > "$R/etc/tuned/profiles/pipa-powersave/tuned.conf" <<'TUNED'
[main]
summary=Xiaomi Pad 6: power saver (big cores capped at 1.5 GHz)

[cpu]
governor=schedutil

[sysfs]
/sys/devices/system/cpu/cpufreq/policy4/scaling_max_freq=1500000
/sys/devices/system/cpu/cpufreq/policy7/scaling_max_freq=1500000
TUNED
cat > "$R/etc/tuned/profiles/pipa-balanced/tuned.conf" <<'TUNED'
[main]
summary=Xiaomi Pad 6: balanced

[cpu]
governor=schedutil
TUNED
cat > "$R/etc/tuned/profiles/pipa-performance/tuned.conf" <<'TUNED'
[main]
summary=Xiaomi Pad 6: performance (CPUs at full clock)

[cpu]
governor=performance
TUNED
cat > "$R/etc/tuned/ppd.conf" <<'TUNED'
[main]
default=balanced
battery_detection=false
sysfs_acpi_monitor=false

[profiles]
power-saver=pipa-powersave
balanced=pipa-balanced
performance=pipa-performance
TUNED
in_chroot "systemctl enable tuned.service tuned-ppd.service"

# Xiaomi Smart Pen: it charges wirelessly on the magnetic strip through the
# Nuvolta NU1665 chip, which shows up as power supply "nuvolta-1665" (present =
# pen attached, capacity = pen battery). The driver sends no change events, so
# a small user service polls it and shows desktop notifications.
cat > "$R/usr/local/bin/pipa-pen-notify" <<'PEN'
#!/bin/sh
PSY=/sys/class/power_supply/nuvolta-1665
[ -d "$PSY" ] || exit 0
notify() { notify-send -a "Smart Pen" -i input-tablet "$1" "$2"; }
capacity() {
	c=$(cat "$PSY/capacity" 2>/dev/null) || c=-1
	[ "$c" -ge 0 ] 2>/dev/null && [ "$c" -le 100 ] && echo "$c" || echo -1
}
last=0 full=0 n=0
while :; do
	present=$(cat "$PSY/present" 2>/dev/null || echo 0)
	if [ "$present" = 1 ] && [ "$last" != 1 ]; then
		sleep 5   # the chip needs a moment to read the pen's battery
		c=$(capacity)
		if [ "$c" -ge 0 ]; then notify "Pen charging" "Battery: $c%"
		else notify "Pen attached" "Charging"; fi
		full=0 n=0
	elif [ "$present" = 1 ]; then
		n=$((n + 1))
		if [ $((n % 12)) -eq 0 ] && [ "$full" = 0 ] && [ "$(capacity)" = 100 ]; then
			notify "Pen fully charged" "Battery: 100%"; full=1
		fi
	elif [ "$last" = 1 ]; then
		notify "Pen detached" ""
	fi
	last=$present
	sleep 5
done
PEN
chmod 755 "$R/usr/local/bin/pipa-pen-notify"
cat > "$R/usr/lib/systemd/user/pipa-pen-notify.service" <<'PEN'
[Unit]
Description=Notifications for Xiaomi Smart Pen charging
PartOf=graphical-session.target
After=graphical-session.target

[Service]
ExecStart=/usr/local/bin/pipa-pen-notify
Restart=on-failure

[Install]
WantedBy=graphical-session.target
PEN
in_chroot "systemctl --global enable pipa-pen-notify.service"

# Auto-rotate at login: the accelerometer is on the sensor DSP, which needs
# ~50 s after boot before it delivers data. KWin claims it at login, gets
# nothing and never retries, so rotation only works after the auto-rotate
# policy is changed. pipa-autorotate-kick waits for the sensor and does that.
cat > "$R/usr/local/bin/pipa-autorotate-kick" <<'ROT'
#!/bin/sh
# The accelerometer sits on the sensor DSP (SLPI), which needs ~50 s after
# boot before it delivers data. KWin claims the sensor at login, gets no
# readings and never asks again, so auto-rotate stays dead until the policy
# is changed. Wait until iio-sensor-proxy has opened the accelerometer (it
# logs the mount matrix then), then switch each output's auto-rotate policy
# off and back on, which makes KWin claim the sensor again.
i=0
while [ $i -lt 120 ]; do
	[ -n "$(journalctl -b -q -u iio-sensor-proxy -g 'Mount matrix' -n 1 2>/dev/null)" ] && break
	sleep 2
	i=$((i + 2))
done
sleep 2
kscreen-doctor -o 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' |
	awk '/^Output:/ { o = $3 } /Auto Rotate Policy:/ { print o, $4 }' |
	while read -r out pol; do
		case "$pol" in never|incapable|"") continue ;; esac
		kscreen-doctor "output.$out.autoRotatePolicy.never" >/dev/null 2>&1
		sleep 1
		kscreen-doctor "output.$out.autoRotatePolicy.$pol" >/dev/null 2>&1
		echo "re-enabled auto-rotate on $out ($pol)"
	done
exit 0
ROT
chmod 755 "$R/usr/local/bin/pipa-autorotate-kick"
cat > "$R/usr/lib/systemd/user/pipa-autorotate-kick.service" <<'ROT'
[Unit]
Description=Re-enable auto-rotate once the sensor DSP is ready
After=graphical-session.target plasma-kwin_wayland.service
PartOf=graphical-session.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/pipa-autorotate-kick

[Install]
WantedBy=graphical-session.target
ROT
in_chroot "systemctl --global enable pipa-autorotate-kick.service"

# Start in landscape. The panel is portrait (1800x2880), so KWin starts the
# login screen and new sessions upright until the accelerometer is ready.
# Give Plasma Login Manager's KWin and new users a display config with the
# built-in screen rotated to landscape (camera on top) at scale 2.25.
mkdir -p "$R/etc/skel/.config" "$R/var/lib/plasmalogin/.config"
cat > "$R/etc/skel/.config/kwinoutputconfig.json" <<'KWIN'
[
    {
        "name": "outputs",
        "data": [
            {
                "abmLevel": 0,
                "allowDdcCi": true,
                "allowSdrSoftwareBrightness": false,
                "autoBrightnessCurve": [
                    [
                        0,
                        1
                    ]
                ],
                "autoRotation": "InTabletMode",
                "automaticBrightness": false,
                "brightness": 0.9,
                "colorPowerTradeoff": "PreferEfficiency",
                "colorProfileSource": "sRGB",
                "connectorName": "DSI-1",
                "detectedDdcCi": false,
                "edrPolicy": "always",
                "hdrColorProfileSource": "EDID",
                "hdrIccProfilePath": "",
                "highDynamicRange": false,
                "iccProfilePath": "",
                "maxBitsPerColor": 0,
                "mode": {
                    "cvt": {
                        "clock": 785245,
                        "flags": 0,
                        "hdisplay": 1800,
                        "hskew": 0,
                        "hsyncEnd": 2004,
                        "hsyncStart": 2000,
                        "htotal": 2096,
                        "vdisplay": 2880,
                        "vscan": 0,
                        "vsyncEnd": 2908,
                        "vsyncStart": 2906,
                        "vtotal": 3122
                    },
                    "flags": 1
                },
                "overscan": 0,
                "rgbRange": "Automatic",
                "scale": 2.25,
                "sdrBrightness": 200,
                "sdrGamutWideness": 0,
                "sharpness": 0,
                "transform": "Rotated270",
                "vrrPolicy": "Never",
                "wideColorGamut": false
            }
        ]
    },
    {
        "name": "setups",
        "data": [
            {
                "lidClosed": false,
                "outputs": [
                    {
                        "enabled": true,
                        "outputIndex": 0,
                        "position": {
                            "x": 0,
                            "y": 0
                        },
                        "priority": 1,
                        "replicationSource": ""
                    }
                ]
            }
        ]
    }
]
KWIN
cp "$R/etc/skel/.config/kwinoutputconfig.json" "$R/var/lib/plasmalogin/.config/"
in_chroot "chown -R plasmalogin:plasmalogin /var/lib/plasmalogin/.config"

# Wi-Fi power saving on the ath11k chip stalls traffic for seconds at a time
# without disconnecting, which breaks streaming (YouTube stops after the
# buffered part). Turn it off.
mkdir -p "$R/etc/NetworkManager/conf.d"
cat > "$R/etc/NetworkManager/conf.d/wifi-powersave.conf" <<'NM'
[connection]
wifi.powersave = 2
NM

# Fallback Wi-Fi MAC if pipa-macaddr finds no factory address: ath11k would
# make up a random one every boot, so have NetworkManager use a generated MAC
# that stays the same across reboots (pmOS does the same). A fixed stable-id
# gives one MAC for all networks, derived from this install's NetworkManager
# secret key. /run/NetworkManager/conf.d/60-pipa-factory-mac.conf overrides it:
# NetworkManager reads /usr/lib, then /run, then /etc (file names only order
# files within that), so this must not be in /etc, or it would win.
mkdir -p "$R/usr/lib/NetworkManager/conf.d"
cat > "$R/usr/lib/NetworkManager/conf.d/50-pipa-stable-mac.conf" <<'NM'
[device]
wifi.scan-rand-mac-address=yes

[connection]
wifi.cloned-mac-address=stable
connection.stable-id=pipa
NM

# WirePlumber settings from pmOS's soc-qcom package (16-bit, 48 kHz, large
# buffers for all ALSA devices). Without them PipeWire opens the sound card
# with settings the Pad 6's speaker amplifiers (aw88261) can't start with
# ("start failure (-1)"), and there is no sound.
mkdir -p "$R/etc/wireplumber/wireplumber.conf.d"
if [ -f "$WORK/pmos_root/usr/share/wireplumber/wireplumber.conf.d/51-qcom.conf" ]; then
	cp "$WORK/pmos_root/usr/share/wireplumber/wireplumber.conf.d/51-qcom.conf" \
		"$R/etc/wireplumber/wireplumber.conf.d/51-qcom.conf"
else
	cat > "$R/etc/wireplumber/wireplumber.conf.d/51-qcom.conf" <<'WP'
monitor.alsa.rules = [
  {
    matches = [
      { node.name = "~alsa_input.*" },
      { node.name = "~alsa_output.*" }
    ]
    actions = {
      update-props = {
        audio.format         = "S16LE"
        audio.rate           = 48000
        api.alsa.period-size = 4096
        api.alsa.period-num  = 6
        api.alsa.headroom    = 512
      }
    }
  }
]
WP
fi

# Sensors (accelerometer for auto-rotate, light, proximity): build and install
# hexagonrpcd, libssc and iio-sensor-proxy with libssc. The HexagonFS files
# were copied from pmOS above, so install.sh doesn't download them.
log "Building sensor support (hexagonrpcd, libssc, iio-sensor-proxy)"
cp -r "$(dirname "$(readlink -f "$0")")/pipa-sensors" "$R/root/pipa-sensors"
in_chroot "/root/pipa-sensors/install.sh"
rm -rf "$R/root/pipa-sensors"

# Mark every boot successful in the Android A/B slot metadata, or the
# bootloader switches to the other slot (no U-Boot there) after ~7 reboots and
# the tablet ends up in fastboot. base-devel is already there from the sensor
# build above.
log "Building qbootctl"
cp -r "$(dirname "$(readlink -f "$0")")/pipa-qbootctl" "$R/var/tmp/pipa-qbootctl"
in_chroot "useradd -r -d /var/tmp/pipa-qbootctl pipa-qbootctl-build &&
	chown -R pipa-qbootctl-build: /var/tmp/pipa-qbootctl &&
	cd /var/tmp/pipa-qbootctl &&
	runuser -u pipa-qbootctl-build -- makepkg -f --noconfirm &&
	pacman -U --noconfirm /var/tmp/pipa-qbootctl/qbootctl-*.pkg.tar.* &&
	userdel pipa-qbootctl-build &&
	systemctl enable qbootctl.service"
rm -rf "$R/var/tmp/pipa-qbootctl"

log "Copying bootloader, kernel and device tree from postmarketOS"
cp -r "$WORK/pmos_boot/." "$R/boot/"
rm -f "$R/boot/loader/entries/"*.conf
for i in $E_INITRDS; do rm -f "$R/boot/$i"; done

# Keep the initramfs minimal. In the pipa kernel, UFS storage, loop, ext4,
# vfat and the display/GPU driver (msm) are built in, so no modules are needed
# to reach the root partition. Drivers that are modules (touchscreen, DSPs via
# qcom_q6v5_pas, qrtr, Wi-Fi...) must NOT load from the initramfs: their
# firmware and qrtr are only on the root partition, and a driver that fails
# there does not retry after boot. udev loads them from the real system.
#
# The built-in GPU driver asks for its firmware early, so that firmware goes
# into the initramfs (a650 = Adreno 650; the zap shader is device-specific).
GPU_FW=$(cd "$R" && find usr/lib/firmware \( -name 'a650_*' -o -path '*xiaomi/pipa*zap*' \) \
	\( -type f -o -type l \) 2>/dev/null | sed 's|^|/|' | sort | tr '\n' ' ' || true)
log "GPU firmware for the initramfs: ${GPU_FW:-none found}"
mkdir -p "$R/etc/mkinitcpio.conf.d"
cat > "$R/etc/mkinitcpio.conf.d/pipa.conf" <<EOF
# See scripts/build-arch.sh: everything needed to boot is built into the kernel
MODULES=()
FILES=($GPU_FW)
# udev-based initramfs, so the pipa-subpart hook can run before the root mount
HOOKS=(base udev modconf keyboard keymap block pipa-subpart filesystems fsck)
EOF

# The image is flashed into the Android 'userdata' partition and has its own
# partition table (4096-byte sectors) inside it. Linux does not look for
# partitions inside a partition, so map userdata as a loop device first; then
# root=UUID=... finds the root partition on /dev/loop0p2.
# (postmarketOS's own initramfs does the same for its "subpartitions".)
mkdir -p "$R/etc/initcpio/install" "$R/etc/initcpio/hooks"
cat > "$R/etc/initcpio/install/pipa-subpart" <<'HOOK'
#!/bin/bash
build() {
	add_module loop
	# util-linux losetup under its own name: busybox's may lack -b
	add_binary /usr/bin/losetup /usr/bin/losetup-ul
	add_runscript
}
help() {
	echo "Map the partitions inside the Android userdata partition (Xiaomi Pad 6)"
}
HOOK
cat > "$R/etc/initcpio/hooks/pipa-subpart" <<'HOOK'
#!/usr/bin/ash
run_hook() {
	local dev=/dev/disk/by-partlabel/userdata i=0
	# UFS can take a moment to show up
	while [ ! -b "$dev" ] && [ "$i" -lt 20 ]; do
		sleep 1
		i=$((i + 1))
	done
	if [ ! -b "$dev" ]; then
		err "pipa-subpart: $dev not found"
		return 1
	fi
	# Already mapped (hook ran twice)?
	if losetup-ul -j "$dev" | grep -q .; then
		return 0
	fi
	msg ":: pipa-subpart: mapping partitions inside $dev"
	losetup-ul -b 4096 -P -f "$dev" || err "pipa-subpart: losetup failed"
	udevadm settle
}
HOOK
cat > "$R/etc/mkinitcpio.d/pipa.preset" <<EOF
# Kernel from postmarketOS (linux-xiaomi-pipa); not managed by pacman
ALL_kver="$KVER"
PRESETS=('default')
default_image="/boot/initramfs-arch.img"
# autodetect would look at the build machine, not the tablet
default_options="-S autodetect"
EOF
log "Building initramfs"
in_chroot "mkinitcpio -p pipa"

log "Writing systemd-boot entry"
mkdir -p "$R/boot/loader/entries"
{
	echo "title   Arch Linux ARM"
	echo "linux   $E_LINUX"
	echo "initrd  /initramfs-arch.img"
	[ -n "$E_DTB" ] && echo "devicetree $E_DTB"
	echo "options root=UUID=$ROOT_UUID rw $E_OPTIONS"
} > "$R/boot/loader/entries/arch.conf"
cat "$R/boot/loader/entries/arch.conf"
cat > "$R/boot/loader/loader.conf" <<EOF
default arch.conf
timeout 0
EOF

log "System configuration"
cat > "$R/etc/fstab" <<EOF
UUID=$ROOT_UUID  /      ext4  rw,relatime  0 1
# nofail: a /boot problem must not stop the tablet from booting
UUID=$ESP_UUID  /boot  vfat  rw,relatime,fmask=0077,dmask=0077,nofail,x-systemd.device-timeout=10s  0 2
EOF
echo "$HOSTNAME" > "$R/etc/hostname"

[ -e "$R/usr/share/zoneinfo/$TIMEZONE" ] || die "unknown TIMEZONE: $TIMEZONE"
ln -sf "/usr/share/zoneinfo/$TIMEZONE" "$R/etc/localtime"
if ! grep -q "^$LOCALE " "$R/etc/locale.gen"; then
	grep -q "^#$LOCALE " "$R/etc/locale.gen" || die "unknown LOCALE: $LOCALE"
	sed -i "s/^#$LOCALE /$LOCALE /" "$R/etc/locale.gen"
fi
in_chroot "locale-gen"
echo "LANG=$LOCALE" > "$R/etc/locale.conf"
echo "KEYMAP=$KEYMAP" > "$R/etc/vconsole.conf"

log "Users"
if [ "$REMOVE_ALARM_USER" = "yes" ] && in_chroot "id alarm" >/dev/null 2>&1; then
	in_chroot "userdel -r alarm"
fi
if [ -n "$USERNAME" ]; then
	# Only groups that exist on this system
	GROUPS_OK=$(for g in $USER_GROUPS; do
		in_chroot "getent group $g" >/dev/null 2>&1 && printf '%s,' "$g"
	done; true)
	in_chroot "id $USERNAME" >/dev/null 2>&1 || \
		in_chroot "useradd -m -s /bin/bash ${GROUPS_OK:+-G ${GROUPS_OK%,}} $USERNAME"
	# Passwords go in on stdin, so they never show up in the build log
	printf '%s:%s\n' "$USERNAME" "$PASSWORD" | arch-chroot "$R" chpasswd
	echo '%wheel ALL=(ALL:ALL) ALL' > "$R/etc/sudoers.d/10-wheel"
	chmod 440 "$R/etc/sudoers.d/10-wheel"
fi
if [ -n "$ROOT_PASSWORD" ]; then
	printf 'root:%s\n' "$ROOT_PASSWORD" | arch-chroot "$R" chpasswd
else
	in_chroot "passwd -l root"
	# With root locked, systemd's emergency/rescue shell normally refuses to
	# start ("the root account is locked"), leaving no way to see what went
	# wrong. Allow it anyway: the bootloader is unlocked, so anyone holding
	# the tablet can get root through fastboot regardless.
	for unit in emergency rescue; do
		mkdir -p "$R/etc/systemd/system/$unit.service.d"
		cat > "$R/etc/systemd/system/$unit.service.d/sulogin-force.conf" <<'UNIT'
[Service]
Environment=SYSTEMD_SULOGIN_FORCE=1
UNIT
	done
fi

# Keep the journal on disk, so logs of a failed boot can be read afterwards
mkdir -p "$R/var/log/journal" "$R/etc/systemd/journald.conf.d"
cat > "$R/etc/systemd/journald.conf.d/persistent.conf" <<'UNIT'
[Journal]
Storage=persistent
UNIT

log "Enabling services: NetworkManager sshd $SERVICES"
in_chroot "systemctl enable NetworkManager sshd $SERVICES"
# Arch Linux ARM enables systemd-networkd for its wired en*/eth* configs.
# NetworkManager handles all networking here, so networkd only adds a
# systemd-networkd-wait-online that times out (and fails) at every boot.
# systemd-resolved stays: NetworkManager uses it for DNS.
in_chroot "systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service 2>/dev/null || true"
rm -f "$R/etc/systemd/network/en.network" "$R/etc/systemd/network/eth.network"

if [ -n "$CUSTOMIZE_SCRIPT" ]; then
	log "Running $(basename "$CUSTOMIZE_SCRIPT")"
	cp "$CUSTOMIZE_SCRIPT" "$R/root/arch-customize.sh"
	arch-chroot "$R" /usr/bin/env USERNAME="$USERNAME" HOSTNAME="$HOSTNAME" \
		/bin/bash /root/arch-customize.sh
	rm -f "$R/root/arch-customize.sh"
fi

in_chroot "pacman -Scc $PACMAN_OPTS >/dev/null || true"

log "Unmounting"
# gpg-agent started by pacman-key would keep the rootfs busy
chroot "$R" gpgconf --homedir /etc/pacman.d/gnupg --kill all 2>/dev/null || true
sync
umount -R "$R"
losetup -d "$BOOT_DEV" "$ROOT_DEV"

# Same format as the pmOS image: Android sparse, much smaller to upload, and
# 'fastboot flash' takes it directly
log "Writing sparse image $OUT_IMG"
rm -f "$OUT_IMG"
img2simg "$ARCH_RAW" "$OUT_IMG"
log "Done: $OUT_IMG"
