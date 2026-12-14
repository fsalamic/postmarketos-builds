# postmarketOS for xiaomi-pipa

This repository provides CI for building postmarketOS images for the xiaomi-pipa (Xiaomi Pad 6) device from upstream pmaports (`device/testing/device-xiaomi-pipa`), as a console-only image and with KDE Plasma Desktop. Images are built weekly, every Friday at midnight UTC.

The Xiaomi Pad 6 ships with one of two display panels, CSOT or Tianma, and each needs its own kernel package. Every image is therefore built twice: artifacts are named `xiaomi-pipa-<panel>-<none|plasma>`. Pick the one that matches your tablet's panel.

Login Credentials (if required):

- **Username:** `user`
- **Password:** `147147`

## Downloading

You can download any built image from the [Actions tab](https://github.com/pipa-project/postmarketos-builds/actions). A GitHub account is required to download images.
