# postmarketOS for xiaomi-pipa

This repository provides CI for building postmarketOS images for the xiaomi-pipa (Xiaomi Pad 6) device from upstream pmaports (`device/testing/device-xiaomi-pipa`), as a console-only image and with KDE Plasma Desktop. Images are built weekly, every Friday at midnight UTC.

The Xiaomi Pad 6 ships with one of two display panels, CSOT or Tianma, and each needs its own kernel package. Only Tianma images are built: artifacts are named `xiaomi-pipa-tianma-<none|plasma|kernel>`. To also build CSOT, add `"csot"` to the `panel` list in `.github/workflows/build.yml`.

Login Credentials (if required):

- **Username:** `user`
- **Password:** `147147`

## Downloading

You can download any built image from the [Actions tab](https://github.com/pipa-project/postmarketos-builds/actions). A GitHub account is required to download images.
