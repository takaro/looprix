#!/bin/sh
# For testing: Place built Looprix.driver in HAL and restart coreaudiod (requires admin password).
set -eu
src="$(cd "$(dirname "$0")" && pwd)/build/Looprix.driver"
rm -rf /Library/Audio/Plug-Ins/HAL/Looprix.driver
cp -R "$src" /Library/Audio/Plug-Ins/HAL/
chown -R root:wheel /Library/Audio/Plug-Ins/HAL/Looprix.driver
killall coreaudiod
