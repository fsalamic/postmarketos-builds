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

## U-Boot

The tablet boots through U-Boot, flashed to the Android `boot` partition. It maps the `userdata` partition, where the image goes, and starts systemd-boot from it over UEFI. The separate **Build U-Boot for pipa** workflow ([`.github/workflows/uboot.yml`](.github/workflows/uboot.yml)) builds it following the [device wiki page](https://wiki.nura.eco/wiki/Xiaomi_Pad_6_(xiaomi-pipa)) and uploads `u-boot-xiaomi-pipa`. Run it from the Actions tab (Run workflow); you only need it once.

## Installing

See the [device wiki page](https://wiki.nura.eco/wiki/Xiaomi_Pad_6_(xiaomi-pipa)) for unlocking the bootloader, checking your panel and backing up Android first. Then, in fastboot mode (Volume Down + Power while plugging in USB):

```
fastboot erase dtbo
fastboot flash boot u-boot-xiaomi-pipa.img
fastboot flash userdata <image>.img    # wipes all Android data
fastboot reboot
```

`<image>.img` is the rootfs image from the `none`, `plasma` or `arch` artifact. Never flash the kernel artifact to `boot` or use `pmbootstrap flasher flash_kernel`: that overwrites U-Boot. Don't use `qbootctl` either: switching boot slots with it can leave the tablet stuck in fastboot (see the wiki for the fix).

## Downloading

You can download any built image from the [Actions tab](https://github.com/pipa-project/postmarketos-builds/actions). A GitHub account is required to download images.
