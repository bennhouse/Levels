#!/bin/zsh
# Removes the Levels audio driver and restarts Core Audio. Asks for your password.
set -euo pipefail
sudo rm -rf /Library/Audio/Plug-Ins/HAL/LevelsDriver.driver
sudo killall coreaudiod
echo "Removed the Levels driver."
