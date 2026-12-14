#!/bin/bash
# Runs inside the Arch Linux ARM image at the end of the build, as root,
# after packages are installed and the user is created.
# Use it for anything arch-pipa.conf doesn't cover: config files, extra
# pacman repositories, dotfiles for the user, etc.
#
# Available variables: USERNAME, HOSTNAME
# Use 'pacman --noconfirm' for installs: nobody can answer prompts here.
set -euo pipefail

# Example: log in to Plasma automatically (uncomment to use)
# mkdir -p /etc/plasmalogin.conf.d
# cat > /etc/plasmalogin.conf.d/autologin.conf <<EOF
# [Autologin]
# User=$USERNAME
# Session=plasma
# EOF

# Example: write a file into the user's home
# install -d -o "$USERNAME" -g "$USERNAME" "/home/$USERNAME/.config"

echo "arch-customize.sh: nothing to do"
