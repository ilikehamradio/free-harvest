#!/usr/bin/env bash
# Build the release files for every supported flash size into dist/<version>/:
#
#   bash tools/build-release.sh
#
# Uses ESP-IDF if idf.py is on the PATH, otherwise Docker. GitHub runs the same
# script when a version tag is pushed (.github/workflows/release.yml).
#
# Each size needs its own files: the app's header records the flash size, and
# the partition table differs. PSRAM makes no difference.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=install.sh
. ./install.sh

CHIP=esp32s3
OUT="$REPO_DIR/dist/v$(fw_version)"
mkdir -p "$OUT"
for FLASH_MB in 4 8 16; do
    choose_layout
    check_build_tools
    build_firmware
    check_images
    cp "$FW_BOOT" "$OUT/bootloader-${LAYOUT_MB}mb.bin"
    cp "$FW_PT" "$OUT/partition-table-${LAYOUT_MB}mb.bin"
    cp "$FW_APP" "$OUT/hr_wifi_adapter-${LAYOUT_MB}mb.bin"
    cp "$FW_OTA" "$OUT/ota_data_initial.bin"   # the same for every size
done
say
ok "Release files are in $OUT"
ls -l "$OUT"
