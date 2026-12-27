#!/usr/bin/env bash
# Tests for install.sh. No hardware, no network, no ESP-IDF needed:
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
    stat uname id git ln sha256sum shasum stty cp ls sort seq env printf sleep cut; do
    p="$(command -v "$t" 2>/dev/null || true)"
    [[ -n "$p" && "$p" == /* ]] && ln -sf "$p" "$SYSBIN/$t"
done

# new_env STUB...: a fresh scratch repo, temp dir, log and PATH.
new_env() {
    T="$(mktemp -d "$WORK/case.XXXXXX")"
    mkdir -p "$T/repo/main" "$T/bin" "$T/tmp" "$T/dev" "$T/state" "$T/releases/files"
    cp "$ROOT/install.sh" "$T/repo/"
    cp "$ROOT"/partitions*.csv "$ROOT/CMakeLists.txt" "$ROOT/sdkconfig.defaults" "$T/repo/"
    cp "$ROOT/main/hr_http.h" "$T/repo/main/"
    local s
    for s in "$@"; do ln -s "$STUBS/$s" "$T/bin/$s"; done
    : >"$T/log"
    export STUB_LOG="$T/log" STUB_STATE="$T/state" STUB_DIR="$STUBS" STUB_RELEASES="$T/releases"
    export STUB_EXPECT_CSV
    STUB_EXPECT_CSV="$(printf 'key,type,encoding,value\nhrwifi,namespace,,\nssid,data,string,"%s"\npw,data,string,"%s"' "$FAKE_SSID" "$FAKE_PASS")"
    unset STUB_CHIP STUB_FLASH STUB_PSRAM STUB_ESPTOOL_VER STUB_FAIL_COUNT STUB_SERIAL_LINE STUB_BUILD \
        STUB_IMAGE_CHIP STUB_NVS STUB_DOCKER STUB_DOCKER_IMAGE STUB_REAL_NVS_PY STUB_VENV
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
        ${STUB_NVS:+STUB_NVS="$STUB_NVS"} ${STUB_VENV:+STUB_VENV="$STUB_VENV"} ${STUB_DOCKER:+STUB_DOCKER="$STUB_DOCKER"} \
        ${STUB_DOCKER_IMAGE:+STUB_DOCKER_IMAGE="$STUB_DOCKER_IMAGE"} ${STUB_REAL_NVS_PY:+STUB_REAL_NVS_PY="$STUB_REAL_NVS_PY"} \
        bash "$T/repo/install.sh" "$@" 2>&1)"
    RC=$?
    LOG="$(cat "$STUB_LOG")"
}

# no_secret_left: the fake password appears in no output, log or file.
no_secret_left() {
    ! has "$OUT" "$FAKE_PASS" && ! has "$LOG" "$FAKE_PASS" \
        && ! grep -rqF -- "$FAKE_PASS" "$T/tmp" "$T/repo" "$T/state" "$T/dev" 2>/dev/null \
        && [[ -z "$(ls -A "$T/tmp")" ]]
}

# Answers for the common path: Wi-Fi yes, name, password, install.
WIFI_ANSWERS="\n$FAKE_SSID\n$FAKE_PASS\n\n"
# And without Wi-Fi: Wi-Fi no, install.
PLAIN_ANSWERS="n\n\n"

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
# shellcheck source=install.sh
. "$ROOT/install.sh"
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

echo "=== the usual run: release, Wi-Fi, 16 MB board ==="
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
STUB_SERIAL_LINE=$'\033[0;32mI (5123) hr_wifi: connected, ip 203.0.113.7\033[0m'
flasher "\n$WIFI_ANSWERS"
check "exits 0 with no Docker, ESP-IDF or jq" '[[ $RC -eq 0 ]]' "$OUT"
check "only five questions" '[[ $(grep -oE "\((Y/n|y/N)\): |Wi-Fi name: |hidden as you type\): |Choose 1 or 2" <<<"$OUT" | wc -l) -eq 5 ]]' "$OUT"
check "finds the board" 'has "$OUT" "Found an ESP32-S3 with 16 MB on $T/dev/ttyUSB0"'
check "checks the download" 'has "$OUT" "Downloaded and checked"'
check "README offsets, plus Wi-Fi at 0x9000" 'R="$T/repo/build-flasher/release-v9.9.9"; has "$LOG" "write-flash 0x0 $R/bootloader.bin 0x8000 $R/partition-table.bin 0xf000 $R/ota_data_initial.bin 0x20000 $R/hr_wifi_adapter.bin 0x9000 "'
check "does not erase the chip" '! has "$LOG" "erase-flash"'
check "CSV went through the pipe intact" 'has "$LOG" "nvsgen csv=match size=0x6000"'
check "Wi-Fi image was mode 600 in a 700 dir" 'has "$LOG" "nvs-mode 600" && has "$LOG" "nvs-dir-mode 700"'
check "Wi-Fi image held the SSID" 'has "$LOG" "nvs-has-ssid"'
NVSP="$(sed -n "s/^nvs-path //p" <<<"$LOG")"
check "Wi-Fi image deleted afterwards" '[[ -n "$NVSP" && ! -e "$NVSP" && ! -e "$(dirname "$NVSP")" ]]'
check "password never shown, logged or left on disk" 'no_secret_left'
check "reads the address from the console" 'has "$OUT" "http://203.0.113.7/"'
check "tells you to reserve the address" 'has "$OUT" "reserve that address"'
check "next step: dryer USB port" 'has "$OUT" "labelled USB, to the"'

echo "=== install tools fetched into a private folder ==="
new_env python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
flasher "\n$WIFI_ANSWERS"
check "no esptool: makes its own copy and installs" '[[ $RC -eq 0 ]] && has "$LOG" "pip install" && has "$LOG" "write-flash 0x0"' "$OUT"
check "kept inside the ignored build folder" '[[ -x "$T/repo/build-flasher/venv/bin/python" ]]'
: >"$STUB_LOG"
flasher "\n$WIFI_ANSWERS"
check "second run reuses it" '[[ $RC -eq 0 ]] && ! has "$LOG" "pip install"' "$OUT"
new_env python3 curl
add_port ttyUSB0 10c4:ea60
STUB_VENV=missing
flasher ""
check "no venv module: says what to install" '[[ $RC -ne 0 ]] && has "$OUT" "apt install python3-venv"' "$OUT"
new_env curl
add_port ttyUSB0 10c4:ea60
flasher ""
check "no Python: clear error" '[[ $RC -ne 0 ]] && has "$OUT" "Python 3 is needed"' "$OUT"

if [[ -n "${REAL_NVS_PY:-}" ]]; then
    echo "=== real NVS generator ==="
    new_env esptool python3 curl
    add_port ttyUSB0 10c4:ea60
    release_fixture ilikehamradio/free-harvest
    STUB_REAL_NVS_PY="$REAL_NVS_PY"
    flasher "\n$WIFI_ANSWERS"
    check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
    check "real image held the SSID" 'has "$LOG" "nvs-has-ssid" && has "$LOG" "nvs-mode 600"'
    NVSP="$(sed -n "s/^nvs-path //p" <<<"$LOG")"
    check "real image deleted" '[[ -n "$NVSP" && ! -e "$NVSP" ]]'
    check "nothing left on disk" 'no_secret_left'
fi

echo "=== Wi-Fi skipped or mistyped ==="
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
flasher "\n$PLAIN_ANSWERS"
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "saved settings left alone" '! has "$LOG" "0x9000" && ! has "$LOG" "nvsgen"'
check "explains the setup hotspot" 'has "$OUT" "HR-Adapter-Setup" && has "$OUT" "http://192.168.4.1"'
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
STUB_SERIAL_LINE='W (9000) hr_wifi: join failed 5 times (reason 15)'
flasher "\n\n$FAKE_SSID\nshort\n$FAKE_PASS\n\n"
check "too short a password is refused, then accepted" '[[ $RC -eq 0 ]] && has "$OUT" "8 to 63 characters" && no_secret_left' "$OUT"
check "a wrong password is explained, with the phone setup" 'has "$OUT" "couldn'"'"'t join" && has "$OUT" "HR-Adapter-Setup"'
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
flasher "\n\n$FAKE_SSID\n\ny\n\n"
check "open network accepted" '[[ $RC -eq 0 ]] && has "$LOG" "0x9000"' "$OUT"

echo "=== esptool v4 spellings ==="
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
STUB_ESPTOOL_VER=4
flasher "\n$WIFI_ANSWERS"
check "uses flash_id and write_flash" '[[ $RC -eq 0 ]] && has "$LOG" " flash_id" && has "$LOG" " write_flash 0x0 "' "$OUT"

echo "=== wrong boards are refused ==="
for c in esp32 s2 c3; do
    new_env esptool python3 curl
    add_port ttyUSB0 10c4:ea60
    STUB_CHIP=$c
    flasher ""
    check "$c refused before any question" '[[ $RC -ne 0 ]] && has "$OUT" "will not work" && has "$OUT" "need an ESP32-S3" && ! has "$LOG" "write-flash"' "$OUT"
done

echo "=== finding the board ==="
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
STUB_FAIL_COUNT=1
flasher "\n\n$PLAIN_ANSWERS"
check "no answer: explains BOOT/RESET, retry works" '[[ $RC -eq 0 ]] && has "$OUT" "Hold BOOT, tap RESET"' "$OUT"
new_env esptool python3 curl
flasher "\n"
check "nothing plugged in: explains, looks again" '[[ $RC -ne 0 && $(grep -c "No board found" <<<"$OUT") -eq 2 ]] && has "$OUT" "some only charge"' "$OUT"
new_env esptool python3 curl
add_port ttyACM0 303a:1001
add_port ttyUSB0 10c4:ea60
flasher "$PLAIN_ANSWERS" --dry-run --build
check "picks the UART bridge over native USB" 'has "$OUT" "on $T/dev/ttyUSB0"'
new_env esptool python3 curl
add_port ttyACM0 303a:1001
flasher "\n"
check "wrong socket: says which to use, stops" '[[ $RC -eq 0 ]] && has "$OUT" "Move it to the socket labelled UART" && ! has "$LOG" "flash-id"'
new_env esptool idf.py python3
add_port ttyUSB0
add_port ttyUSB1
flasher "2\n$PLAIN_ANSWERS" --dry-run --build
check "two unknown ports: asks, uses the choice" '[[ $RC -eq 0 ]] && has "$OUT" "-p $T/dev/ttyUSB1"' "$OUT"

echo "=== stopping and erasing ==="
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
flasher "\n\n$FAKE_SSID\n$FAKE_PASS\nn\n"
check "answering no installs nothing" '[[ $RC -eq 0 ]] && ! has "$LOG" "write-flash" && ! has "$LOG" "curl" && no_secret_left'
flasher "\n\n$FAKE_SSID\n"
check "input closed mid-way: stops, nothing left" '[[ $RC -ne 0 ]] && has "$OUT" "input closed" && no_secret_left'
flasher "\n$PLAIN_ANSWERS" --erase
check "--erase warns, and wipes before writing" '[[ $RC -eq 0 ]] && has "$OUT" "will be wiped" && [[ "$(grep -oE "erase-flash|write-flash" "$STUB_LOG" | head -1)" == erase-flash ]]' "$OUT"

echo "=== releases ==="
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture SloPOS/free-harvest
flasher "\n$PLAIN_ANSWERS"
check "another project's release is never used by itself" '[[ $RC -ne 0 ]] && has "$OUT" "get a release of ilikehamradio/free-harvest" && ! has "$LOG" "SloPOS" && ! has "$LOG" "write-flash"' "$OUT"
flasher "$PLAIN_ANSWERS" --download --repo SloPOS/free-harvest
check "--repo picks another, --download skips the question" '[[ $RC -eq 0 ]] && has "$OUT" "Found SloPOS/free-harvest v9.9.9" && ! has "$OUT" "Which firmware"' "$OUT"

echo "=== choosing the firmware ==="
new_env esptool idf.py python3 curl
add_port ttyUSB0 10c4:ea60
flasher "3\n2\n$PLAIN_ANSWERS"
check "option 2 builds from source; a wrong answer asks again" '[[ $RC -eq 0 ]] && has "$OUT" "type 1 or 2" && has "$LOG" "idf.py -C" && ! has "$LOG" "curl "' "$OUT"
check "shows the disclaimer first" '[[ "$(grep -n "USE AT YOUR OWN RISK" <<<"$OUT" | cut -d: -f1)" -lt "$(grep -n "Looking for the board" <<<"$OUT" | cut -d: -f1)" ]] && has "$OUT" "at your own risk?"'

echo "=== release problems ==="
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest hr_wifi_adapter.bin
flasher "\n$PLAIN_ANSWERS" --erase
check "bad checksum: refused, deleted, board not wiped" '[[ $RC -ne 0 ]] && has "$OUT" "doesn'"'"'t match its published SHA-256" && [[ ! -e "$T/repo/build-flasher/release-v9.9.9/hr_wifi_adapter.bin" ]] && ! has "$LOG" "write-flash" && ! has "$LOG" "erase-flash"'
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
sed -i.bak 's/"digest"/"nodigest"/g' "$T/releases/ilikehamradio_free-harvest.json"
flasher "\n$PLAIN_ANSWERS"
check "missing checksum: refused" '[[ $RC -ne 0 ]] && has "$OUT" "no published checksum" && ! has "$LOG" "write-flash"' "$OUT"
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
STUB_FLASH=4MB
release_fixture ilikehamradio/free-harvest
flasher "\n$PLAIN_ANSWERS"
check "8 MB release on a 4 MB board: refused, points to --build" '[[ $RC -ne 0 ]] && has "$OUT" "laid out for 8 MB" && has "$OUT" "build from source" && ! has "$LOG" "write-flash"'
new_env esptool python3 curl
add_port ttyUSB0 10c4:ea60
release_fixture ilikehamradio/free-harvest
flasher "\n$PLAIN_ANSWERS" --dry-run
check "dry run prints the downloads, writes nothing" '[[ $RC -eq 0 ]] && has "$OUT" "[dry-run] curl -fL" && [[ ! -e "$T/repo/build-flasher" ]] && ! has "$LOG" "write-flash"' "$OUT"

# sized_release: the fake release, with one set of files per flash size.
sized_release() {
    local f mb d a assets="" csv
    release_fixture ilikehamradio/free-harvest
    for mb in 4 8 16; do
        case $mb in 4) csv=partitions-4mb.csv ;; 8) csv=partitions.csv ;; 16) csv=partitions-16mb.csv ;; esac
        make_pt "$ROOT/$csv" "$T/releases/files/partition-table-${mb}mb.bin"
        make_image "$T/releases/files/bootloader-${mb}mb.bin" 9
        make_image "$T/releases/files/hr_wifi_adapter-${mb}mb.bin" 9
    done
    for f in "$T"/releases/files/*mb.bin "$T/releases/files/ota_data_initial.bin"; do
        a="$(basename "$f")"
        d="$(sha256sum "$f" | cut -d' ' -f1)"
        assets+="${assets:+,}{\"name\":\"$a\",\"browser_download_url\":\"https://github.com/x/y/releases/download/v9.9.9/$a\",\"digest\":\"sha256:$d\"}"
    done
    printf '{"tag_name":"v9.9.9","assets":[%s]}\n' "$assets" >"$T/releases/ilikehamradio_free-harvest.json"
}
for mb in 4 8 16 32; do
    new_env esptool python3 curl
    add_port ttyUSB0 10c4:ea60
    STUB_FLASH=${mb}MB
    sized_release
    flasher "\n$PLAIN_ANSWERS"
    want=$mb; [[ $mb == 32 ]] && want=16
    check "$mb MB board downloads the $want MB files" '[[ $RC -eq 0 && $(grep -c "^curl.*-${want}mb.bin$" "$STUB_LOG") -eq 3 && $(grep -c "^curl.*mb.bin$" "$STUB_LOG") -eq 3 ]] && has "$LOG" "write-flash"' "$OUT"
done

echo "=== --build with ESP-IDF ==="
new_env esptool idf.py python3
add_port ttyUSB0 10c4:ea60
flasher "$WIFI_ANSWERS" --build
check "exits 0" '[[ $RC -eq 0 ]]' "$OUT"
check "built with the 16 MB layout" 'grep -q "CONFIG_PARTITION_TABLE_CUSTOM_FILENAME=\"partitions-16mb.csv\"" "$T/repo/build-flasher/esp32s3-16mb/sdkconfig.flasher"'
check "flashes all five images" 'has "$LOG" "write-flash 0x0 $T/repo/build-flasher/esp32s3-16mb/bootloader/bootloader.bin" && has "$LOG" " 0x9000 "'
check "the checkout's sdkconfig is untouched" '[[ ! -e "$T/repo/sdkconfig" ]] && no_secret_left'
new_env esptool idf.py python3
add_port ttyUSB0 10c4:ea60
STUB_FLASH=4MB
flasher "$PLAIN_ANSWERS" --build
check "4 MB board gets the 4 MB layout" '[[ $RC -eq 0 && -d "$T/repo/build-flasher/esp32s3-4mb" ]]' "$OUT"
new_env esptool idf.py python3
add_port ttyUSB0 10c4:ea60
flasher "$WIFI_ANSWERS" --build --dry-run
check "dry run prints the build, runs nothing" '[[ $RC -eq 0 ]] && has "$OUT" "[dry-run] idf.py -C" && ! has "$LOG" "idf.py -C" && [[ ! -e "$T/repo/build-flasher" ]] && no_secret_left' "$OUT"
new_env esptool idf.py python3
add_port ttyUSB0 10c4:ea60
STUB_BUILD=fail
flasher "$WIFI_ANSWERS" --build --erase
check "failed build: message, board not touched" '[[ $RC -ne 0 ]] && has "$OUT" "the build failed" && ! has "$LOG" "write-flash" && ! has "$LOG" "erase-flash" && no_secret_left'
new_env esptool idf.py python3
add_port ttyUSB0 10c4:ea60
STUB_IMAGE_CHIP=0
flasher "$WIFI_ANSWERS" --build
check "wrong-chip image refused" '[[ $RC -ne 0 ]] && has "$OUT" "is not an ESP32-S3 image" && ! has "$LOG" "write-flash"'

echo "=== --build with Docker ==="
new_env esptool python3 docker
add_port ttyUSB0 10c4:ea60
flasher "n\n\n\n" --build
check "image missing: asks, pulls, builds, flashes" '[[ $RC -eq 0 ]] && has "$LOG" "docker pull espressif/idf:v6.0.1" && has "$LOG" "docker run --rm -u" && has "$LOG" "write-flash"' "$OUT"
new_env esptool python3 docker
add_port ttyUSB0 10c4:ea60
STUB_DOCKER=down
flasher "" --build
check "Docker not running: clear error before any question" '[[ $RC -ne 0 ]] && has "$OUT" "not running"' "$OUT"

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
