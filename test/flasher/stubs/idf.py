#!/usr/bin/env bash
# Fake idf.py: "builds" by writing fake images and a real partition table
# compiled from the CSV the overlay names.   STUB_BUILD=fail  STUB_IMAGE_CHIP=N
set -u
# shellcheck source=test/flasher/lib.sh
. "$STUB_DIR/../lib.sh"
echo "idf.py $*" >>"$STUB_LOG"
[[ "${1:-}" == --version ]] && { echo "ESP-IDF v6.0.1"; exit 0; }
proj="" bdir="" target="" defaults="" prev=""
for a in "$@"; do
    case "$prev" in
        -C) proj="$a" ;;
        -B) bdir="$a" ;;
        -D) case "$a" in
                IDF_TARGET=*) target="${a#IDF_TARGET=}" ;;
                SDKCONFIG_DEFAULTS=*) defaults="${a#SDKCONFIG_DEFAULTS=}" ;;
            esac ;;
    esac
    prev="$a"
done
[[ "${STUB_BUILD:-ok}" == fail ]] && { echo "region 'dram0_0_seg' overflowed"; exit 2; }
overlay="${defaults##*;}"
csv=$(sed -n 's/^CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="\(.*\)"$/\1/p' "$overlay")
case "$target" in esp32s3) id=9; boot=0x0 ;; esp32s2) id=2; boot=0x1000 ;; *) id=0; boot=0x1000 ;; esac
id="${STUB_IMAGE_CHIP:-$id}"
mkdir -p "$bdir/bootloader" "$bdir/partition_table"
make_image "$bdir/bootloader/bootloader.bin" "$id"
make_image "$bdir/hr_wifi_adapter.bin" "$id"
printf '\377%.0s' $(seq 1 64) >"$bdir/ota_data_initial.bin"
make_pt "$proj/$csv" "$bdir/partition_table/partition-table.bin"
printf -- '--flash-mode dio --flash-freq 80m --flash-size 16MB\n%s bootloader/bootloader.bin\n0x8000 partition_table/partition-table.bin\n0xf000 ota_data_initial.bin\n0x20000 hr_wifi_adapter.bin\n' "$boot" >"$bdir/flash_args"
echo "Project build complete."
