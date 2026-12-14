# postmarketOS for xiaomi-pipa

This repository provides CI for building postmarketOS images for the xiaomi-pipa (Xiaomi Pad 6) device from upstream pmaports (`device/testing/device-xiaomi-pipa`), as a console-only image and with KDE Plasma Desktop. Images are built weekly, every Friday at midnight UTC.

The Xiaomi Pad 6 ships with one of two display panels, CSOT or Tianma, and each needs its own kernel package. Only Tianma images are built: artifacts are named `xiaomi-pipa-tianma-<none|plasma|kernel>`. To also build CSOT, add `"csot"` to the `panel` list in `.github/workflows/build.yml`.

Login Credentials (if required):

- **Username:** `user`
- **Password:** `147147`

## Arch Linux ARM image

The workflow also builds an Arch Linux ARM (aarch64) image, `xiaomi-pipa-tianma-arch`, with KDE Plasma. It uses the kernel, bootloader and firmware from the postmarketOS image and is flashed the same way.

- Settings (packages, user, password, size, timezone...): [`arch-pipa.conf`](arch-pipa.conf)
- Extra setup run inside the image during the build: [`arch-customize.sh`](arch-customize.sh)
- The build itself: [`scripts/build-arch.sh`](scripts/build-arch.sh)

The kernel is not managed by pacman: kernel updates come from rebuilding the image.

## Downloading

You can download any built image from the [Actions tab](https://github.com/pipa-project/postmarketos-builds/actions). A GitHub account is required to download images.
