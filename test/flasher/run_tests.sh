#!/usr/bin/env bash
# Tests for tools/flash.sh. No hardware, no network, no ESP-IDF needed:
# esptool, idf.py, docker, curl and python3 are fake executables on PATH
# (test/flasher/stubs), serial ports are plain files, and the script runs in a
# scratch copy of the repo so nothing is written to this checkout.
#
#   bash test/flasher/run_tests.sh
#
# Set REAL_NVS_PY to a Python that has esp_idf_nvs_partition_gen installed to
# also make (and then check the removal of) a real NVS image.
# Assertions are strings run later by check() (eval), so their $vars are
# single-quoted on purpose (SC2016), and variables they read look unused
# to shellcheck (SC2034).
# shellcheck disable=SC2016,SC2034
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
STUBS="$HERE/stubs"
# shellcheck source=test/flasher/lib.sh
. "$HERE/lib.sh"

REAL_PYTHON3="$(command -v python3 || true)"
export REAL_PYTHON3

PASS=0
FAIL=0
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fh-flasher-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

FAKE_SSID="TestNet"
FAKE_PASS="not-a-real-pass"

t_pass() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
t_fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" | sed 's/^/        /' | tail -n 25; }
check() { if eval "$2"; then t_pass "$1"; else t_fail "$1" "${3:-}"; fi; }
has()  { grep -qF -- "$2" <<<"$1"; }

# A PATH holding only the stubs we ask for plus the plain system tools the
# script uses, so a real esptool, idf.py or docker on this machine is never
# reached.
SYSBIN="$WORK/sysbin"
mkdir -p "$SYSBIN"
for t in bash sh awk sed grep od tr wc head tail cat mktemp chmod rm mkdir readlink dirname basename \
    stat uname id git jq sha256sum shasum stty cp ls sort seq env printf sleep cut; do
    p="$(command -v "$t" 2>/dev/null || true)"
    [[ -n "$p" && "$p" == /* ]] && ln -sf "$p" "$SYSBIN/$t"
done

# new_env STUB...: a fresh scratch repo, temp dir, log and PATH.
new_env() {
    T="$(mktemp -d "$WORK/case.XXXXXX")"
    mkdir -p "$T/repo/tools" "$T/repo/main" "$T/bin" "$T/tmp" "$T/dev" "$T/state" "$T/releases/files"
    cp "$ROOT/tools/flash.sh" "$T/repo/tools/"
    cp "$ROOT"/partitions*.csv "$ROOT/CMakeLists.txt" "$ROOT/sdkconfig.defaults" "$T/repo/"
    cp "$ROOT/main/hr_http.h" "$T/repo/main/"
    git -C "$T/repo" init -q
    git -C "$T/repo" remote add origin https://github.com/example-owner/free-harvest.git
    local s
    for s in "$@"; do ln -s "$STUBS/$s" "$T/bin/$s"; done
    : >"$T/log"
    export STUB_LOG="$T/log" STUB_STATE="$T/state" STUB_DIR="$STUBS" STUB_RELEASES="$T/releases"
    export STUB_EXPECT_CSV
    STUB_EXPECT_CSV="$(printf 'key,type,encoding,value\nhrwifi,namespace,,\nssid,data,string,"%s"\npw,data,string,"%s"' "$FAKE_SSID" "$FAKE_PASS")"
    unset STUB_CHIP STUB_FLASH STUB_PSRAM STUB_ESPTOOL_VER STUB_FAIL_COUNT STUB_SERIAL_LINE STUB_BUILD \
        STUB_IMAGE_CHIP STUB_NVS STUB_DOCKER STUB_DOCKER_IMAGE STUB_REAL_NVS_PY
}

# add_port NAME [VENDOR:PRODUCT]: a fake serial port (a plain file) with an
# optional fake sysfs entry.
add_port() {
    : >"$T/dev/$1"
    if [[ -n "${2:-}" ]]; then
        local dev="$T/sys/devices/usb1/$1"
        mkdir -p "$dev/$1:1.0/tty/$1" "$T/sys/class/tty/$1"
        printf '%s\n' "${2%%:*}" >"$dev/idVendor"
        printf '%s\n' "${2##*:}" >"$dev/idProduct"
        ln -s "$dev/$1:1.0" "$T/sys/class/tty/$1/device"
    fi
}

# flasher ANSWERS [ARGS...]: run the script; sets OUT and RC.
flasher() {
    local answers="$1"
    shift
    OUT="$(printf '%b' "$answers" | env -i HOME="$T" PATH="$T/bin:$SYSBIN" TMPDIR="$T/tmp" \
        FH_DEV_GLOBS="$T/dev/tty*" FH_SYSFS="$T/sys" FH_SERIAL_WAIT=2 \
        STUB_LOG="$STUB_LOG" STUB_STATE="$STUB_STATE" STUB_DIR="$STUB_DIR" STUB_RELEASES="$STUB_RELEASES" \
        STUB_EXPECT_CSV="$STUB_EXPECT_CSV" REAL_PYTHON3="$REAL_PYTHON3" \
        ${STUB_CHIP:+STUB_CHIP="$STUB_CHIP"} ${STUB_FLASH:+STUB_FLASH="$STUB_FLASH"} \
        ${STUB_PSRAM:+STUB_PSRAM="$STUB_PSRAM"} ${STUB_ESPTOOL_VER:+STUB_ESPTOOL_VER="$STUB_ESPTOOL_VER"} \
        ${STUB_FAIL_COUNT:+STUB_FAIL_COUNT="$STUB_FAIL_COUNT"} ${STUB_SERIAL_LINE:+STUB_SERIAL_LINE="$STUB_SERIAL_LINE"} \
        ${STUB_BUILD:+STUB_BUILD="$STUB_BUILD"} ${STUB_IMAGE_CHIP:+STUB_IMAGE_CHIP="$STUB_IMAGE_CHIP"} \
        ${STUB_NVS:+STUB_NVS="$STUB_NVS"} ${STUB_DOCKER:+STUB_DOCKER="$STUB_DOCKER"} \
        ${STUB_DOCKER_IMAGE:+STUB_DOCKER_IMAGE="$STUB_DOCKER_IMAGE"} ${STUB_REAL_NVS_PY:+STUB_REAL_NVS_PY="$STUB_REAL_NVS_PY"} \
        bash "$T/repo/tools/flash.sh" "$@" 2>&1)"
    RC=$?
    LOG="$(cat "$STUB_LOG")"
}

# no_secret_left: the fake password appears in no output, log or file.
no_secret_left() {
    ! has "$OUT" "$FAKE_PASS" && ! has "$LOG" "$FAKE_PASS" \
        && ! grep -rqF -- "$FAKE_PASS" "$T/tmp" "$T/repo" "$T/state" "$T/dev" 2>/dev/null \
        && [[ -z "$(ls -A "$T/tmp")" ]]
}

# Answers for the common path: confirm detected board, build, Wi-Fi yes,
# SSID, password twice, continue, no erase, flash.
WIFI_ANSWERS="\n1\ny\n$FAKE_SSID\n$FAKE_PASS\n$FAKE_PASS\ny\nn\ny\n"

# release_fixture OWNER_NAME [BAD_DIGEST_FOR]: a fake release with digests.
release_fixture() {
    local slug="$1" badfor="${2:-}" f d assets=""
    make_image "$T/releases/files/bootloader.bin" 9
    make_image "$T/releases/files/hr_wifi_adapter.bin" 9
    printf '\377%.0s' $(seq 1 64) >"$T/releases/files/ota_data_initial.bin"
    make_pt "$ROOT/partitions.csv" "$T/releases/files/partition-table.bin"
    for f in bootloader.bin partition-table.bin ota_data_initial.bin hr_wifi_adapter.bin; do
        d="$(sha256sum "$T/releases/files/$f" | cut -d' ' -f1)"
        [[ "$f" == "$badfor" ]] && d="0000000000000000000000000000000000000000000000000000000000000000"
        assets+="${assets:+,}{\"name\":\"$f\",\"browser_download_url\":\"https://github.com/$slug/releases/download/v9.9.9/$f\",\"digest\":\"sha256:$d\"}"
    done
    printf '{"tag_name":"v9.9.9","assets":[%s]}\n' "$assets" >"$T/releases/${slug/\//_}.json"
}

# Source the script's functions for the unit tests.
# shellcheck source=tools/flash.sh
. "$ROOT/tools/flash.sh"
set +e +u +o pipefail

echo "=== parsing esptool output ==="
V5_S3=$'esptool v5.1.0\nConnected to ESP32-S3 on /dev/ttyUSB0:\nChip type:          ESP32-S3 (QFN56) (revision v0.2)\nFeatures:           Wi-Fi, BT 5 (LE), Dual Core + LP Core, 240MHz, Embedded PSRAM 8MB (AP_3v3)\nCrystal frequency:  40MHz\n\nFlash Memory Information:\n=========================\nManufacturer: c8\nDevice: 4018\nDetected flash size: 16MB\n'
check "v5 ESP32-S3 N16R8" '[[ "$(parse_chip_info "$V5_S3")" == "esp32s3|ESP32-S3 (QFN56) (revision v0.2)|16|8" ]]' "$(parse_chip_info "$V5_S3")"
V4_S3=$'esptool.py v4.7.0\r\nSerial port /dev/ttyUSB0\r\nConnecting....\r\nDetecting chip type... ESP32-S3\r\nChip is ESP32-S3 (QFN56) (revision v0.1)\r\nFeatures: WiFi, BLE\r\nDetected flash size: 8MB\r\n'
check "v4 ESP32-S3 8 MB, no PSRAM, CRLF" '[[ "$(parse_chip_info "$V4_S3")" == "esp32s3|ESP32-S3 (QFN56) (revision v0.1)|8|" ]]' "$(parse_chip_info "$V4_S3")"
V4_ESP32=$'Detecting chip type... ESP32\nChip is ESP32-D0WD-V3 (revision v3.1)\nFeatures: WiFi, BT, Dual Core\nDetected flash size: 4MB\n'
check "v4 classic ESP32" '[[ "$(parse_chip_info "$V4_ESP32")" == esp32\|ESP32-D0WD-V3* ]]' "$(parse_chip_info "$V4_ESP32")"
V5_ESP32=$'Connected to ESP32 on /dev/ttyUSB0:\nChip type:          ESP32-D0WD-V3 (revision v3.1)\nDetected flash size: 4MB\n'
check "v5 classic ESP32" '[[ "$(parse_chip_info "$V5_ESP32")" == esp32\|* ]]'
V4_OLD_ESP32=$'Chip is ESP32-D0WDQ6 (revision 1)\nDetected flash size: 4MB\n'
check "old esptool, 'Chip is' only" '[[ "$(parse_chip_info "$V4_OLD_ESP32")" == esp32\|* ]]'
check "ESP32-S2" '[[ "$(parse_chip_info $'"'"'Connected to ESP32-S2 on x:\nChip type:          ESP32-S2FH4 (revision v1.0)\nDetected flash size: 4MB'"'"')" == "esp32s2|ESP32-S2FH4 (revision v1.0)|4|" ]]'
check "ESP32-C3 is 'other'" '[[ "$(parse_chip_info $'"'"'Connected to ESP32-C3 on x:\nChip type:          ESP32-C3 (QFN32)'"'"')" == other\|* ]]'
check "no chip in a failed connect" '[[ "$(parse_chip_info "A fatal error occurred: Failed to connect")" == "|||" ]]'
check "flash size Unknown is left empty" '[[ "$(parse_chip_info $'"'"'Connected to ESP32-S3 on x:\nDetected flash size: Unknown'"'"' | cut -d"|" -f3)" == "" ]]'

echo "=== partition tables ==="
check "partitions.csv (8 MB)" '[[ "$(layout_from_csv "$ROOT/partitions.csv")" == "36864 24576 61440 131072 7471104" ]]'
check "partitions-4mb.csv" '[[ "$(layout_from_csv "$ROOT/partitions-4mb.csv")" == "36864 24576 61440 131072 4194304" ]]'
check "partitions-16mb.csv" '[[ "$(layout_from_csv "$ROOT/partitions-16mb.csv")" == "36864 24576 61440 131072 16777216" ]]'
for c in partitions.csv partitions-4mb.csv partitions-16mb.csv; do
    make_pt "$ROOT/$c" "$WORK/pt.bin"
    check "binary table matches $c" '[[ "$(layout_from_bin "$WORK/pt.bin")" == "$(layout_from_csv "$ROOT/$c")" ]]'
done
printf 'not a partition table' >"$WORK/junk.bin"
check "junk table is rejected" '! layout_from_bin "$WORK/junk.bin" >/dev/null'
for mb in 2 4 8 16 32; do
    PT_CSV=""
    pt_for_flash "$mb" >/dev/null 2>&1
    case "$mb" in 2) want="" ;; 4) want=partitions-4mb.csv ;; 8) want=partitions.csv ;; *) want=partitions-16mb.csv ;; esac
    check "$mb MB flash -> ${want:-refused}" '[[ "$PT_CSV" == "$want" ]]'
done
make_image "$WORK/img.bin" 9
check "image chip id S3 = 9" '[[ "$(image_chip_id "$WORK/img.bin")" == 9 ]]'
check "non-image has no chip id" '[[ -z "$(image_chip_id "$WORK/junk.bin")" ]]'

echo "=== Wi-Fi values ==="
check "CSV quoting keeps commas and quotes" '[[ "$(csv_field "a,b \"c\"")" == "\"a,b \"\"c\"\"\"" ]]'
WIFI_SSID="Test,Net" WIFI_PASS="$FAKE_PASS"
check "nvs_csv layout (namespace hrwifi, keys ssid/pw)" '[[ "$(nvs_csv)" == "$(printf "key,type,encoding,value\nhrwifi,namespace,,\nssid,data,string,\"Test,Net\"\npw,data,string,\"%s\"" "$FAKE_PASS")" ]]'
WIFI_SSID="" WIFI_PASS=""
check "open network (empty) accepted" 'wifi_pass_ok ""'
check "7 characters refused" '! wifi_pass_ok "1234567"'
check "8 characters accepted" 'wifi_pass_ok "12345678"'
check "63 characters accepted" 'wifi_pass_ok "$(printf "x%.0s" $(seq 1 63))"'
check "64 non-hex refused" '! wifi_pass_ok "$(printf "x%.0s" $(seq 1 64))"'
check "64 hex accepted" 'wifi_pass_ok "$(printf "a%.0s" $(seq 1 64))"'

echo "=== serial ports ==="
new_env
add_port ttyUSB0 10c4:ea60
add_port ttyACM0 303a:1001
add_port ttyUSB1
FH_SYSFS="$T/sys"
check "CP2102 is the UART port" '[[ "$(port_kind "$T/dev/ttyUSB0")" == uart ]]'
check "303a is the native USB port" '[[ "$(port_kind "$T/dev/ttyACM0")" == native ]]'
check "unknown device" '[[ -z "$(port_kind "$T/dev/ttyUSB1")" ]]'
check "macOS name: cu.usbserial is UART" '[[ "$(port_kind /dev/cu.usbserial-0001)" == uart ]]'
FH_SYSFS=/sys

echo "=== dry run: S3 16 MB, local ESP-IDF, Wi-Fi ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_PSRAM=8
flasher "$WIFI_ANSWERS" --dry-run
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "auto-picks the UART port" 'has "$OUT" "Found the board'"'"'s UART port: $T/dev/ttyUSB0"'
check "shows chip, flash and PSRAM" 'has "$OUT" "ESP32-S3 (QFN56)" && has "$OUT" "Flash:  16 MB" && has "$OUT" "PSRAM:  8 MB"'
check "picks partitions-16mb.csv" 'has "$OUT" "partition table: partitions-16mb.csv"'
check "prints idf.py build with its own sdkconfig" 'has "$OUT" "[dry-run] idf.py -C" && has "$OUT" "SDKCONFIG=$T/repo/build-flasher/esp32s3-16mb/sdkconfig"'
check "prints write-flash with README offsets + NVS at 0x9000" 'has "$OUT" "write-flash 0x0 $T/repo/build-flasher/esp32s3-16mb/bootloader/bootloader.bin 0x8000 $T/repo/build-flasher/esp32s3-16mb/partition_table/partition-table.bin 0xf000 $T/repo/build-flasher/esp32s3-16mb/ota_data_initial.bin 0x20000 $T/repo/build-flasher/esp32s3-16mb/hr_wifi_adapter.bin 0x9000"'
check "NVS generator shown with size 0x6000" 'has "$OUT" "generate /dev/stdin <temp dir>/nvs.bin 0x6000"'
check "esptool only read the board" '! has "$LOG" "write-flash" && ! has "$LOG" "erase-flash" && has "$LOG" "flash-id"'
check "idf.py not run" '! has "$LOG" "idf.py -C"'
check "nothing written to the repo" '[[ ! -e "$T/repo/build-flasher" ]]'
check "password never shown, logged or stored" 'no_secret_left'
check "says nothing was flashed" 'has "$OUT" "Dry run finished"'

echo "=== real run (stubs): build, Wi-Fi image, flash, find the address ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_SERIAL_LINE=$'\033[0;32mI (5123) hr_wifi: connected, ip 203.0.113.7\033[0m'
flasher "$WIFI_ANSWERS"
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "built with the 16 MB overlay" 'grep -q "CONFIG_PARTITION_TABLE_CUSTOM_FILENAME=\"partitions-16mb.csv\"" "$T/repo/build-flasher/esp32s3-16mb/sdkconfig.flasher"'
check "CSV went through the pipe intact" 'has "$LOG" "nvsgen csv=match size=0x6000"'
check "write-flash carries all five images" 'has "$LOG" "write-flash 0x0 " && has "$LOG" " 0x9000 " && has "$LOG" "nvs.bin"'
check "NVS image was mode 600 in a 700 dir" 'has "$LOG" "nvs-mode 600" && has "$LOG" "nvs-dir-mode 700"'
check "NVS image held the SSID" 'has "$LOG" "nvs-has-ssid"'
NVSP="$(sed -n "s/^nvs-path //p" <<<"$LOG")"
check "NVS image deleted after flashing" '[[ -n "$NVSP" && ! -e "$NVSP" && ! -e "$(dirname "$NVSP")" ]]'
check "password never shown, logged or left on disk" 'no_secret_left'
check "reads the address from the console" 'has "$OUT" "http://203.0.113.7/"'
check "next step: dryer USB port" 'has "$OUT" "freeze dryer'"'"'s USB-A port"'
check "the checkout's sdkconfig is untouched" '[[ ! -e "$T/repo/sdkconfig" ]]'

if [[ -n "${REAL_NVS_PY:-}" ]]; then
    echo "=== real NVS generator ==="
    new_env esptool idf.py python3 docker
    add_port ttyUSB0 10c4:ea60
    STUB_REAL_NVS_PY="$REAL_NVS_PY"
    flasher "$WIFI_ANSWERS"
    check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
    check "real image held the SSID" 'has "$LOG" "nvs-has-ssid" && has "$LOG" "nvs-mode 600"'
    NVSP="$(sed -n "s/^nvs-path //p" <<<"$LOG")"
    check "real image deleted" '[[ -n "$NVSP" && ! -e "$NVSP" ]]'
    check "nothing left on disk" 'no_secret_left'
fi

echo "=== Wi-Fi skipped: hotspot flow ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
flasher "\n1\nn\ny\nn\ny\n"
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "no NVS image flashed" '! has "$LOG" "0x9000" && ! has "$LOG" "nvsgen"'
check "explains the setup hotspot" 'has "$OUT" "HR-Adapter-Setup" && has "$OUT" "http://192.168.4.1"'

echo "=== password checks ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
flasher "\n1\ny\n$FAKE_SSID\nshort\n$FAKE_PASS\nnot-the-same-pass\n$FAKE_PASS\n$FAKE_PASS\ny\nn\ny\n" --dry-run
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "too short is refused" 'has "$OUT" "8 to 63 characters"'
check "a mismatch is refused" 'has "$OUT" "don'"'"'t match"'
check "summary says password set, never the password" 'has "$OUT" "\"$FAKE_SSID\" (password set)" && no_secret_left'

echo "=== esptool v4 spellings ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_ESPTOOL_VER=4 STUB_FLASH=8MB
flasher "$WIFI_ANSWERS"
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "uses flash_id and write_flash" 'has "$LOG" " flash_id" && has "$LOG" " write_flash 0x0 "'
check "8 MB -> partitions.csv" 'has "$OUT" "partition table: partitions.csv"'

echo "=== classic ESP32 and S2 are refused ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_CHIP=esp32
flasher "\n"
check "classic ESP32 exits non-zero" '[[ $RC -ne 0 ]]'
check "says it will not work" 'has "$OUT" "classic ESP32" && has "$OUT" "will not work"'
check "nothing flashed" '! has "$LOG" "write-flash"'
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_CHIP=s2
flasher "\n"
check "S2 exits non-zero with the RAM reason" '[[ $RC -ne 0 ]] && has "$OUT" "ESP32-S2 can'"'"'t run"'
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_CHIP=c3
flasher "\n"
check "ESP32-C3 refused" '[[ $RC -ne 0 ]] && has "$OUT" "does not support"'
new_env idf.py python3 docker
flasher "y\n5\n"
check "menu: classic ESP32 refused" '[[ $RC -ne 0 ]] && has "$OUT" "will not work"'

echo "=== detection fails: retry, then the menu ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_CHIP=fail
flasher "\nm\n3\n1\nn\ny\nn\ny\n" --dry-run
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "explains BOOT/RESET" 'has "$OUT" "Hold BOOT, tap RESET"'
check "retried once before the menu" '[[ $(grep -c "flash-id" <<<"$LOG") -eq 2 ]]'
check "menu 3 -> 4 MB layout" 'has "$OUT" "partition table: partitions-4mb.csv"'
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_FAIL_COUNT=1
flasher "\n\n1\nn\ny\nn\ny\n" --dry-run
check "a retry after BOOT/RESET detects the board" '[[ $RC -eq 0 ]] && has "$OUT" "Flash:  16 MB"' "$OUT"

echo "=== port choice ==="
new_env esptool idf.py python3 docker
add_port ttyACM0 303a:1001
add_port ttyUSB0 10c4:ea60
flasher "\n1\nn\ny\nn\ny\n" --dry-run
check "picks the UART bridge over native USB" 'has "$OUT" "UART port: $T/dev/ttyUSB0"'
new_env esptool idf.py python3 docker
add_port ttyACM0 303a:1001
flasher "n\n"
check "native-only port warns and can be declined" '[[ $RC -eq 0 ]] && has "$OUT" "chip'"'"'s own USB port" && ! has "$LOG" "flash-id"'
new_env esptool idf.py python3 docker
add_port ttyUSB0
add_port ttyUSB1
flasher "2\n\n1\nn\ny\nn\ny\n" --dry-run
check "two unknown ports: asks, uses the choice" '[[ $RC -eq 0 ]] && has "$OUT" "-p $T/dev/ttyUSB1"'

echo "=== no board: build only ==="
new_env idf.py python3 docker
flasher "y\n1\n1\ny\n"
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "builds and says where the firmware is" 'has "$OUT" "Firmware ready in $T/repo/build-flasher/esp32s3-16mb"'
check "no Wi-Fi asked, no esptool used" '! has "$OUT" "Wi-Fi name" && ! has "$LOG" "esptool"'

echo "=== confirmations ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
flasher "\n1\ny\n$FAKE_SSID\n$FAKE_PASS\n$FAKE_PASS\nn\n"
check "declining the summary flashes nothing" '[[ $RC -eq 0 ]] && ! has "$LOG" "write-flash" && ! has "$LOG" "idf.py -C"'
check "and leaves nothing on disk" 'no_secret_left'
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
flasher "\n1\ny\n$FAKE_SSID\n$FAKE_PASS\n$FAKE_PASS\ny\nn\nn\n"
check "declining the flash prompt flashes nothing" '[[ $RC -eq 0 ]] && ! has "$LOG" "write-flash" && no_secret_left'
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
flasher "\n1\nn\ny\ny\ny\ny\n"
check "erase runs before write after two confirmations" '[[ $RC -eq 0 ]] && grep -n "erase-flash\|write-flash" "$STUB_LOG" | head -1 | grep -q erase-flash'
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
flasher "\n1\nn\ny\ny\nn\n"
check "erase declined at the second prompt: nothing done" '[[ $RC -eq 0 ]] && ! has "$LOG" "erase-flash" && ! has "$LOG" "write-flash"'
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
flasher "\n1\ny\n$FAKE_SSID\n"
check "input closed mid-way: stops, nothing left" '[[ $RC -ne 0 ]] && has "$OUT" "input closed" && no_secret_left'

echo "=== build problems ==="
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_BUILD=fail
flasher "$WIFI_ANSWERS"
check "failed build: message, nothing flashed" '[[ $RC -ne 0 ]] && has "$OUT" "the build failed" && ! has "$LOG" "write-flash" && no_secret_left'
new_env esptool idf.py python3 docker
add_port ttyUSB0 10c4:ea60
STUB_IMAGE_CHIP=0
flasher "$WIFI_ANSWERS"
check "wrong-chip image refused" '[[ $RC -ne 0 ]] && has "$OUT" "is not an ESP32-S3 image" && ! has "$LOG" "write-flash"'

echo "=== Docker build ==="
new_env esptool python3 docker
add_port ttyUSB0 10c4:ea60
STUB_DOCKER_IMAGE=present
flasher "\n1\nn\ny\nn\ny\n" --dry-run
check "dry run prints a --rm docker build on the pinned image" 'has "$OUT" "[dry-run] docker run --rm -u" && has "$OUT" "espressif/idf:v6.0.1 idf.py -C"'
new_env esptool python3 docker
add_port ttyUSB0 10c4:ea60
flasher "\n1\nn\ny\ny\nn\ny\nn\n"
check "image missing: asks, pulls, builds, flashes" '[[ $RC -eq 0 ]] && has "$LOG" "docker pull espressif/idf:v6.0.1" && has "$LOG" "write-flash"' "$OUT"
check "offers to remove only the image it pulled" 'has "$OUT" "Remove the ESP-IDF Docker image this script downloaded" && ! has "$LOG" "docker rmi"'
new_env esptool python3 docker
add_port ttyUSB0 10c4:ea60
STUB_DOCKER=down
flasher "\n1\n"
check "Docker not running: clear error" '[[ $RC -ne 0 ]] && has "$OUT" "not running"'
new_env esptool docker
add_port ttyUSB0 10c4:ea60
STUB_NVS=missing
flasher "\n2\n" --dry-run
check "no NVS generator: Wi-Fi falls back to the hotspot" 'has "$OUT" "set up Wi-Fi from the adapter'"'"'s setup hotspot instead"' "$OUT"

echo "=== releases ==="
new_env esptool python3 docker curl
add_port ttyUSB0 10c4:ea60
STUB_FLASH=8MB
release_fixture example-owner/free-harvest
flasher "\n2\ny\n$FAKE_SSID\n$FAKE_PASS\n$FAKE_PASS\ny\nn\ny\n"
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "checks every SHA-256" 'has "$OUT" "All files match their published SHA-256 checksums"'
check "flashes the release with NVS from its own table" 'has "$LOG" "release-v9.9.9/bootloader.bin" && has "$LOG" " 0x9000 "'
check "nothing left on disk" 'no_secret_left'
new_env esptool python3 docker curl
add_port ttyUSB0 10c4:ea60
STUB_FLASH=8MB
release_fixture SloPOS/free-harvest
flasher "\n2\nn\ny\nn\ny\n"
check "fork has no release: falls back to upstream" '[[ $RC -eq 0 ]] && has "$OUT" "example-owner/free-harvest has no releases" && has "$OUT" "Found SloPOS/free-harvest v9.9.9"' "$OUT"
new_env esptool python3 docker curl
add_port ttyUSB0 10c4:ea60
STUB_FLASH=8MB
release_fixture example-owner/free-harvest hr_wifi_adapter.bin
flasher "\n2\nn\ny\n"
check "bad checksum: refused, file deleted" '[[ $RC -ne 0 ]] && has "$OUT" "doesn'"'"'t match its published SHA-256" && [[ ! -e "$T/repo/build-flasher/release-v9.9.9/hr_wifi_adapter.bin" ]] && ! has "$LOG" "write-flash"'
new_env esptool python3 docker curl
add_port ttyUSB0 10c4:ea60
STUB_FLASH=4MB
release_fixture example-owner/free-harvest
flasher "\n2\nn\ny\n"
check "8 MB release on a 4 MB board: refused" '[[ $RC -ne 0 ]] && has "$OUT" "laid out for 8 MB" && ! has "$LOG" "write-flash"'
new_env esptool python3 docker curl
add_port ttyUSB0 10c4:ea60
release_fixture example-owner/free-harvest
flasher "\n2\nn\ny\nn\n"
check "8 MB release on a 16 MB board: warns and asks" '[[ $RC -eq 0 ]] && has "$OUT" "uses 8 MB of your 16 MB" && ! has "$LOG" "write-flash"'
new_env esptool python3 docker curl
add_port ttyUSB0 10c4:ea60
STUB_FLASH=8MB
release_fixture example-owner/free-harvest
flasher "\n2\nn\ny\nn\ny\n" --dry-run
check "dry run prints the downloads" 'has "$OUT" "[dry-run] curl -fL" && [[ ! -e "$T/repo/build-flasher" ]]'

echo "=== options ==="
new_env
flasher "" --help
check "--help" '[[ $RC -eq 0 ]] && has "$OUT" "Usage:"'
flasher "" --bogus
check "unknown option refused" '[[ $RC -ne 0 ]] && has "$OUT" "unknown option"'
flasher "" --repo "not a repo"
check "--repo validated" '[[ $RC -ne 0 ]] && has "$OUT" "OWNER/NAME"'

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
