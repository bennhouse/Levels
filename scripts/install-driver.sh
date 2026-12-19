#!/bin/zsh
# Installs the Levels audio driver and restarts Core Audio (every app's sound stops for a moment).
# Asks for your password: the driver goes in /Library/Audio/Plug-Ins/HAL.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -d build/LevelsDriver.driver ]] || scripts/build-driver.sh
sudo mkdir -p /Library/Audio/Plug-Ins/HAL
sudo rm -rf /Library/Audio/Plug-Ins/HAL/LevelsDriver.driver
sudo ditto build/LevelsDriver.driver /Library/Audio/Plug-Ins/HAL/LevelsDriver.driver
sudo chown -R root:wheel /Library/Audio/Plug-Ins/HAL/LevelsDriver.driver
sudo killall coreaudiod
echo "Installed the Levels driver."
