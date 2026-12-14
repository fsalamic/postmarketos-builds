#!/bin/bash
# Sensor support for the Xiaomi Pad 6 on Arch Linux ARM: accelerometer
# (auto-rotate), light and proximity sensors.
#
# The sensors sit on the Qualcomm sensor DSP (SLPI). Reading them needs:
#   hexagonrpcd          serves the DSP its config files (HexagonFS)
#   libssc               talks to the Sensor Core on the DSP
#   iio-sensor-proxy-ssc iio-sensor-proxy built with libssc, which KDE uses
# plus the HexagonFS files and a udev rule for this board.
#
# Run as root: on the tablet with  sudo ./install.sh  (from this folder), or
# from build-arch.sh inside the image chroot.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
HEXAGONFS=/usr/share/qcom/sm8250/Xiaomi/pipa
FW_REPO=https://github.com/pipa-mainline/xiaomi-pipa-firmware
FW_COMMIT=842d35beffeda8c6d1b0e611b335543bf0e6b41e   # as in pmOS firmware-xiaomi-pipa
BUILDER=pipa-sensors-build

[ "$(id -u)" = 0 ] || { echo "Run this as root (sudo $0)" >&2; exit 1; }

echo "==> Installing build tools"
pacman -S --needed --noconfirm base-devel meson glib2 libgudev polkit libqmi \
	gobject-introspection protobuf protobuf-c python python-protobuf python-gobject qt6-sensors

# makepkg refuses to run as root: build as a temporary user.
BUILD_HOME=$(mktemp -d /var/tmp/pipa-sensors.XXXXXX)
cleanup() {
	userdel "$BUILDER" 2>/dev/null || true
	rm -rf "$BUILD_HOME"
}
trap cleanup EXIT
useradd -r -d "$BUILD_HOME" -s /bin/bash "$BUILDER" 2>/dev/null || true
cp -r "$HERE/hexagonrpcd" "$HERE/libssc" "$HERE/iio-sensor-proxy-ssc" "$BUILD_HOME/"
chown -R "$BUILDER:" "$BUILD_HOME"

build_install() {
	echo "==> Building $1"
	(cd "$BUILD_HOME/$1" && runuser -u "$BUILDER" -- makepkg -f --nocheck --noconfirm)
	pacman -U --noconfirm "$BUILD_HOME/$1"/*.pkg.tar.*
}

build_install hexagonrpcd
build_install libssc
# Arch's iio-sensor-proxy (without libssc) conflicts with ours.
if pacman -Qq iio-sensor-proxy 2>/dev/null | grep -qx iio-sensor-proxy; then
	pacman -Rdd --noconfirm iio-sensor-proxy
fi
build_install iio-sensor-proxy-ssc

if [ ! -d "$HEXAGONFS" ]; then
	echo "==> Downloading the sensor DSP files (HexagonFS)"
	tmp=$(mktemp -d)
	curl -fL "$FW_REPO/archive/$FW_COMMIT.tar.gz" |
		tar -xz -C "$tmp" --strip-components=1 --wildcards '*/usr/share/qcom/sm8250/Xiaomi/pipa/*'
	rm -rf "$tmp$HEXAGONFS/acdb" "$tmp$HEXAGONFS/dsp"
	mkdir -p "$(dirname "$HEXAGONFS")"
	cp -r "$tmp$HEXAGONFS" "$(dirname "$HEXAGONFS")/"
	rm -rf "$tmp"
fi
find "$HEXAGONFS" -type d -exec chmod 755 {} +
find "$HEXAGONFS" -type f -exec chmod 644 {} +

install -Dm644 "$HERE/90-pipa-sensors.rules" /usr/lib/udev/rules.d/90-pipa-sensors.rules
systemd-sysusers /usr/lib/sysusers.d/fastrpc.conf

# On the running tablet, start everything now; in the image build it starts
# on first boot through the udev rules.
if ! systemd-detect-virt -q --chroot && [ -d /run/systemd/system ]; then
	echo "==> Starting the sensor services"
	udevadm control --reload
	udevadm trigger --subsystem-match=misc --action=add
	udevadm settle
	systemctl restart hexagonrpcd-sdsp.service || true
	sleep 3
	systemctl restart iio-sensor-proxy.service || true
	echo "Done. Check with: monitor-sensor"
fi
