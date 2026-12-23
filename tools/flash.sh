#!/usr/bin/env bash
# Free Harvest Flasher
#
# Finds the ESP32 board on a serial port, works out which chip and flash size
# it has, optionally pre-loads your Wi-Fi, then builds (or downloads) the
# matching firmware and flashes it.
#
#   bash tools/flash.sh            interactive
#   bash tools/flash.sh --dry-run  show the build/download/erase/flash commands
#                                  instead of running them
#
# Supported: ESP32-S3 with 4, 8 or 16 MB flash. The classic ESP32 has no USB
# device controller and cannot talk to the dryer. The ESP32-S2 has one, but the
# current firmware does not fit its RAM (the link fails), so it is refused too;
# FH_ALLOW_S2=1 lets a developer try anyway.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

IDF_IMAGE="espressif/idf:v6.0.1"
UPSTREAM_REPO="SloPOS/free-harvest"
BAUD=460800
USER_AGENT="free-harvest-flasher"
# The partition table always sits at 0x8000 (CONFIG_PARTITION_TABLE_OFFSET).
PT_OFFSET=0x8000
# Release assets, in write-flash order.
RELEASE_FILES="bootloader.bin partition-table.bin ota_data_initial.bin hr_wifi_adapter.bin"

# Test hooks (the test harness points these at fake devices).
FH_DEV_GLOBS="${FH_DEV_GLOBS:-/dev/ttyUSB* /dev/ttyACM* /dev/cu.usbserial* /dev/cu.SLAB_USBtoUART* /dev/cu.wchusbserial* /dev/cu.usbmodem*}"
FH_SYSFS="${FH_SYSFS:-/sys}"
FH_SERIAL_WAIT="${FH_SERIAL_WAIT:-60}"
FH_ALLOW_S2="${FH_ALLOW_S2:-0}"

DRY_RUN=0
PORT=""
PORT_KIND=""
RELEASE_REPOS=()

# Board
CHIP=""          # esp32s3 (or esp32s2 with FH_ALLOW_S2=1)
CHIP_DESC=""
FLASH_MB=""
PT_CSV=""
LAYOUT_MB=""
BOOT_OFFSET=""

# Firmware
SOURCE=""        # build | release
BUILDER=""       # local | docker
FW_DIR=""
FW_BOOT="" FW_PT="" FW_OTA="" FW_APP=""
FW_LABEL=""
PULLED_IMAGE=0
ESPTOOL=()
ESPTOOL_MAJOR=5
ESPTOOL_DOCKER=0

# Layout (decimal byte values)
L_NVS_OFF="" L_NVS_SIZE="" L_OTADATA_OFF="" L_APP_OFF="" L_END=""

# Wi-Fi: the password is only ever held in this variable.
WIFI_SSID=""
WIFI_PASS=""
WIFI_SET=0
SECRET_DIR=""
NVS_BIN=""
NVS_GEN=""

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[0;31m' GREEN=$'\033[0;32m' YELLOW=$'\033[1;33m' BLUE=$'\033[0;34m' NC=$'\033[0m'
else
    RED="" GREEN="" YELLOW="" BLUE="" NC=""
fi

say()  { printf '%s\n' "$*"; }
info() { printf '%s%s%s\n' "$YELLOW" "$*" "$NC"; }
ok()   { printf '%s%s%s\n' "$GREEN" "$*" "$NC"; }
err()  { printf '%s%s%s\n' "$RED" "$*" "$NC" >&2; }
die()  { err "Error: $*"; exit 1; }
abort() { say "Aborted. Nothing was flashed."; exit 0; }

usage() {
    cat <<'EOF'
Usage: bash tools/flash.sh [options]

  --dry-run        Show the build, download, erase and flash commands instead
                   of running them. The board is still read (chip and flash
                   size only) so the commands match it. No Wi-Fi image is made.
  --port PORT      Serial port to use, e.g. /dev/ttyUSB0 or /dev/cu.usbserial-1
  --repo OWNER/NAME
                   GitHub repository to download releases from. Default: this
                   checkout's origin, then the upstream project.
  -h, --help       Show this help.
EOF
}

cleanup() {
    local rc=$?
    WIFI_PASS=""
    if [[ -n "$SECRET_DIR" && -d "$SECRET_DIR" ]]; then
        rm -rf "$SECRET_DIR"
    fi
    exit "$rc"
}

# run CMD...: run a command, or print it under --dry-run.
run() {
    if [[ "$DRY_RUN" == 1 ]]; then
        printf '%s[dry-run]%s' "$BLUE" "$NC"
        printf ' %q' "$@"
        printf '\n'
        return 0
    fi
    "$@"
}

# ask PROMPT: read one line into REPLY. Stops the script if input is closed.
ask() {
    REPLY=""
    printf '%s' "$1"
    if ! IFS= read -r REPLY; then
        printf '\n'
        die "no answer (input closed). Nothing was flashed."
    fi
}

# ask_secret PROMPT: like ask, without echoing what is typed.
ask_secret() {
    REPLY=""
    printf '%s' "$1"
    if ! IFS= read -rs REPLY; then
        printf '\n'
        die "no answer (input closed). Nothing was flashed."
    fi
    printf '\n'
}

# ask_yn PROMPT DEFAULT(y|n): returns 0 for yes.
ask_yn() {
    if [[ "$2" == "y" ]]; then
        ask "$1 (Y/n): "
        [[ ! "$REPLY" =~ ^[Nn] ]]
    else
        ask "$1 (y/N): "
        [[ "$REPLY" =~ ^[Yy] ]]
    fi
}

byte_len() { printf '%s' "$1" | wc -c | tr -d ' '; }

hex() { printf '0x%x' "$1"; }

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# ---------------------------------------------------------------------------
# Parsers (pure functions; the test harness calls these directly)
# ---------------------------------------------------------------------------

# parse_chip_info TEXT: read esptool flash-id output (v4 or v5) and print
# "family|description|flash_mb|psram_mb". family is esp32s3, esp32s2, esp32,
# other, or empty when no chip was seen.
parse_chip_info() {
    printf '%s\n' "$1" | tr -d '\r' | awk '
        /^Connected to ESP32[-A-Za-z0-9]* on / { if (name == "") name = $3 }
        /^Detecting chip type/ {
            for (i = 1; i <= NF; i++) if ($i ~ /^ESP32/) { if (name == "") name = $i }
        }
        /^Chip (is|type:)/ {
            d = $0
            sub(/^Chip (is|type:)[ \t]*/, "", d)
            if (desc == "") desc = d
        }
        /Embedded PSRAM [0-9]+MB/ {
            if (match($0, /Embedded PSRAM [0-9]+MB/)) {
                p = substr($0, RSTART + 15, RLENGTH - 17)
                if (psram == "") psram = p
            }
        }
        /^Detected flash size:/ {
            f = $4
            if (f ~ /^[0-9]+MB$/) { sub(/MB$/, "", f); if (flash == "") flash = f }
        }
        END {
            if (name == "" && desc != "") { split(desc, a, " "); name = a[1] }
            fam = ""
            if (name ~ /^ESP32-S3/) fam = "esp32s3"
            else if (name ~ /^ESP32-S2/) fam = "esp32s2"
            else if (name == "ESP32" || name ~ /^ESP32-(D0|D2|PICO|U4|S0)/) fam = "esp32"
            else if (name ~ /^ESP32/) fam = "other"
            if (desc == "") desc = name
            printf "%s|%s|%s|%s\n", fam, desc, flash, psram
        }'
}

# Shared awk helper: hex string (with or without 0x) to decimal. Plain awk
# (mawk, BSD awk) has no strtonum.
AWK_HEX='function h2d(s,   i, c, v) { s = tolower(s); sub(/^0x/, "", s); v = 0
    for (i = 1; i <= length(s); i++) { c = index("0123456789abcdef", substr(s, i, 1)); if (c == 0) return -1; v = v * 16 + c - 1 }
    return v }'

# layout_from_csv FILE: print "nvs_off nvs_size otadata_off app_off end" (decimal).
layout_from_csv() {
    awk -F, "$AWK_HEX"'
        /^[ \t]*#/ || NF < 5 { next }
        {
            for (i = 1; i <= NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i)
            off = h2d($4); size = h2d($5)
            if (off < 0 || size < 0) { bad = 1; next }
            if ($2 == "data" && $3 == "nvs" && nvs == "") { nvs = off; nvss = size }
            if ($2 == "data" && $3 == "ota") ota = off
            if ($2 == "app" && $3 == "ota_0") app = off
            if (off + size > end) end = off + size
        }
        END {
            if (bad || nvs == "" || ota == "" || app == "") exit 1
            print nvs, nvss, ota, app, end
        }' "$1"
}

# layout_from_bin FILE: same, from a compiled partition-table.bin (32-byte
# entries: magic AA 50, type, subtype, offset LE32, size LE32, name).
layout_from_bin() {
    od -An -v -tx1 "$1" | awk "$AWK_HEX"'
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        function le(o) { return h2d(b[o+3] b[o+2] b[o+1] b[o]) }
        END {
            for (o = 0; o + 32 <= n; o += 32) {
                if (b[o] != "aa" || b[o+1] != "50") break
                t = b[o+2]; s = b[o+3]; off = le(o+4); size = le(o+8)
                if (t == "01" && s == "02" && nvs == "") { nvs = off; nvss = size }
                if (t == "01" && s == "00") ota = off
                if (t == "00" && s == "10") app = off
                if (off + size > end) end = off + size
            }
            if (nvs == "" || ota == "" || app == "") exit 1
            print nvs, nvss, ota, app, end
        }'
}

# image_chip_id FILE: the chip id in an ESP app/bootloader image header
# (0 = ESP32, 2 = ESP32-S2, 9 = ESP32-S3), or nothing if not an image.
image_chip_id() {
    od -An -v -tx1 -N16 "$1" 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        END {
            if (n < 14 || b[0] != "e9") exit 0
            hex = b[13] b[12]; v = 0
            for (i = 1; i <= 4; i++) v = v * 16 + index("0123456789abcdef", substr(hex, i, 1)) - 1
            print v
        }'
}

chip_image_id() {
    case "$1" in
        esp32s3) echo 9 ;;
        esp32s2) echo 2 ;;
        *) echo -1 ;;
    esac
}

chip_name() {
    case "$1" in
        esp32s3) echo "ESP32-S3" ;;
        esp32s2) echo "ESP32-S2" ;;
        *) echo "$1" ;;
    esac
}

# csv_field VALUE: quote a value for the NVS generator's CSV reader (Python
# csv: commas allowed inside quotes, a quote is written twice).
csv_field() {
    local v="${1//\"/\"\"}"
    printf '"%s"' "$v"
}

# nvs_csv: the NVS image description for the Wi-Fi settings. The firmware
# reads namespace "hrwifi", keys "ssid" and "pw" (main/hr_wifi.c). Only ever
# written to a pipe, never to a file.
nvs_csv() {
    printf 'key,type,encoding,value\n'
    printf 'hrwifi,namespace,,\n'
    printf 'ssid,data,string,%s\n' "$(csv_field "$WIFI_SSID")"
    printf 'pw,data,string,%s\n' "$(csv_field "$WIFI_PASS")"
}

# wifi_pass_ok PASSWORD: what the Wi-Fi driver accepts. Empty means an open
# network; otherwise 8-63 characters, or a 64-digit hex key.
wifi_pass_ok() {
    local n
    n=$(byte_len "$1")
    [[ "$n" -eq 0 ]] && return 0
    [[ "$n" -ge 8 && "$n" -le 63 ]] && return 0
    [[ "$n" -eq 64 && "$1" =~ ^[0-9A-Fa-f]+$ ]] && return 0
    return 1
}

# usb_id PORT: vendor:product of the USB device behind a serial port (Linux
# sysfs), or nothing.
usb_id() {
    local d
    d=$(readlink -f "$FH_SYSFS/class/tty/$(basename "$1")/device" 2>/dev/null) || return 0
    while [[ -n "$d" && "$d" != "/" && "$d" != "." ]]; do
        if [[ -f "$d/idVendor" && -f "$d/idProduct" ]]; then
            printf '%s:%s\n' "$(cat "$d/idVendor")" "$(cat "$d/idProduct")"
            return 0
        fi
        d=$(dirname "$d")
    done
    return 0
}

# port_kind PORT: "uart" for a USB-serial bridge, "native" for the chip's own
# USB, or empty when unknown.
port_kind() {
    local id
    id=$(usb_id "$1")
    case "$id" in
        303a:*) echo native; return ;;
        10c4:ea60|10c4:ea70|1a86:7523|1a86:55d3|1a86:55d4|0403:6001|0403:6010|0403:6014|0403:6015)
            echo uart; return ;;
    esac
    case "$(basename "$1")" in
        cu.usbserial*|cu.SLAB_USBtoUART*|cu.wchusbserial*) echo uart ;;
        cu.usbmodem*) echo native ;;
        *) echo "" ;;
    esac
}

# pt_for_flash MB: pick the partition table for a flash size.
pt_for_flash() {
    local mb="$1"
    if [[ "$mb" -ge 16 ]]; then
        PT_CSV="partitions-16mb.csv"; LAYOUT_MB=16
    elif [[ "$mb" -ge 8 ]]; then
        PT_CSV="partitions.csv"; LAYOUT_MB=8
    elif [[ "$mb" -ge 4 ]]; then
        PT_CSV="partitions-4mb.csv"; LAYOUT_MB=4
    else
        return 1
    fi
}

# ---------------------------------------------------------------------------
# esptool
# ---------------------------------------------------------------------------

find_esptool() {
    local v
    if command -v esptool >/dev/null 2>&1; then
        ESPTOOL=(esptool)
    elif command -v esptool.py >/dev/null 2>&1; then
        ESPTOOL=(esptool.py)
    elif command -v python3 >/dev/null 2>&1 && python3 -c 'import esptool' >/dev/null 2>&1; then
        ESPTOOL=(python3 -m esptool)
    else
        return 1
    fi
    v=$("${ESPTOOL[@]}" version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n1 || true)
    ESPTOOL_MAJOR="${v%%.*}"
    [[ "$ESPTOOL_MAJOR" =~ ^[0-9]+$ ]] || ESPTOOL_MAJOR=4
    return 0
}

# Subcommand names went from flash_id to flash-id in esptool v5.
esp_cmd() {
    if [[ "$ESPTOOL_MAJOR" -ge 5 ]]; then echo "$1"; else echo "${1//-/_}"; fi
}

# esptool_run ARGS...: esptool, local or from the ESP-IDF image.
esptool_run() {
    if [[ "$ESPTOOL_DOCKER" == 1 ]]; then
        local mounts=()
        [[ -n "$FW_DIR" ]] && mounts+=(-v "$FW_DIR:$FW_DIR:ro")
        [[ -n "$SECRET_DIR" ]] && mounts+=(-v "$SECRET_DIR:$SECRET_DIR:ro")
        docker run --rm --device "$PORT:$PORT" ${mounts[@]+"${mounts[@]}"} "$IDF_IMAGE" esptool.py "$@"
    else
        "${ESPTOOL[@]}" "$@"
    fi
}

setup_esptool() {
    if find_esptool; then
        say "  esptool: ${ESPTOOL[*]} (v${ESPTOOL_MAJOR})"
        return 0
    fi
    err "esptool is not installed."
    say "  Install it with:  pipx install esptool   (or: python3 -m pip install --user esptool)"
    if [[ "$(uname -s)" == "Linux" ]] && command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        if ask_yn "  Use the esptool inside the ESP-IDF Docker image instead?" y; then
            ensure_image
            ESPTOOL_DOCKER=1
            # The image's esptool.py takes both spellings; v5 output is parsed the same.
            ESPTOOL_MAJOR=5
            return 0
        fi
    fi
    exit 1
}

# ---------------------------------------------------------------------------
# Docker
# ---------------------------------------------------------------------------

check_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        err "Neither ESP-IDF (idf.py) nor Docker was found."
        say "  Install Docker: https://docs.docker.com/get-docker/"
        say "  Or ESP-IDF:     https://docs.espressif.com/projects/esp-idf/en/stable/esp32s3/get-started/"
        say "  Or re-run and pick option 2 to download a release instead of building."
        exit 1
    fi
    if ! docker info >/dev/null 2>&1; then
        err "Docker is installed but not running, or you lack permission to use it."
        say "  Try:  sudo systemctl start docker"
        say "  Or:   sudo usermod -aG docker \$USER  (then log out and back in)"
        exit 1
    fi
}

ensure_image() {
    if docker image inspect "$IDF_IMAGE" >/dev/null 2>&1; then
        return 0
    fi
    info "  The ESP-IDF build image ($IDF_IMAGE) is not on this computer yet."
    say "  It is a large download (several GB) and takes a while the first time."
    ask_yn "  Download it now?" y || abort
    run docker pull "$IDF_IMAGE"
    [[ "$DRY_RUN" == 1 ]] || PULLED_IMAGE=1
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

pick_port() {
    local p g i kind tag
    local ports=() kinds=() uart=()
    if [[ -n "$PORT" ]]; then
        [[ -e "$PORT" ]] || die "port $PORT does not exist."
        PORT_KIND=$(port_kind "$PORT")
        return 0
    fi
    info "Looking for serial ports..."
    for g in $FH_DEV_GLOBS; do
        for p in $g; do
            [[ -e "$p" ]] || continue
            ports+=("$p")
            kind=$(port_kind "$p")
            kinds+=("$kind")
            [[ "$kind" == uart ]] && uart+=("$p")
        done
    done

    if [[ ${#ports[@]} -eq 0 ]]; then
        err "  No serial port found."
        say "  Plug the board's UART port into this computer (on a DevKitC-1, the"
        say "  USB-C socket labelled UART) with a data cable, not a charge-only one."
        ask_yn "  Continue without a board, to build the firmware only?" n || abort
        PORT=""
        return 0
    elif [[ ${#uart[@]} -eq 1 ]]; then
        PORT="${uart[0]}"
        say "  Found the board's UART port: $PORT"
    elif [[ ${#ports[@]} -eq 1 ]]; then
        PORT="${ports[0]}"
        say "  Using the only serial port: $PORT"
    else
        say "  Serial ports:"
        for i in "${!ports[@]}"; do
            case "${kinds[$i]}" in
                uart) tag="  <- UART port (use this one)" ;;
                native) tag="  (the chip's own USB port: that one is for the dryer)" ;;
                *) tag="" ;;
            esac
            say "    $((i + 1))) ${ports[$i]}$tag"
        done
        ask "  Port [1-${#ports[@]}]: "
        if ! [[ "$REPLY" =~ ^[0-9]+$ ]] || [[ "$REPLY" -lt 1 || "$REPLY" -gt ${#ports[@]} ]]; then
            die "invalid selection."
        fi
        PORT="${ports[$((REPLY - 1))]}"
    fi
    PORT_KIND=$(port_kind "$PORT")

    if [[ ! -r "$PORT" || ! -w "$PORT" ]]; then
        err "  You don't have permission to use $PORT."
        if [[ "$(uname -s)" == "Linux" ]]; then
            say "  Add yourself to its group, then log out and back in:"
            say "    sudo usermod -aG $(stat -c %G "$PORT" 2>/dev/null || echo dialout) \$USER"
        fi
        exit 1
    fi
}

warn_native_port() {
    [[ "$PORT_KIND" == native ]] || return 0
    info "  $PORT looks like the chip's own USB port, not the UART port."
    say "  Flash over the UART port. Once Free Harvest runs, the chip's own USB port"
    say "  becomes the dryer link and stops answering esptool without the BOOT button."
    ask_yn "  Use $PORT anyway?" n || abort
}

detect_board() {
    local out parsed fam desc flash psram
    while true; do
        info "Reading the board on $PORT..."
        out=$(esptool_run -p "$PORT" "$(esp_cmd flash-id)" 2>&1 || true)
        parsed=$(parse_chip_info "$out")
        IFS='|' read -r fam desc flash psram <<<"$parsed"
        [[ -n "$fam" ]] && break
        err "  Couldn't talk to the board."
        say "  Hold BOOT, tap RESET (EN), release BOOT, then try again."
        ask "  Press Enter to retry, or type m to pick the board from a list: "
        if [[ "$REPLY" =~ ^[Mm] ]]; then
            board_menu
            return 0
        fi
    done

    case "$fam" in
        esp32)
            err "  This is a classic ESP32 ($desc)."
            err "  It will not work: it has no USB device controller, so it cannot present"
            err "  itself to the dryer. Free Harvest needs an ESP32-S3."
            exit 1
            ;;
        other)
            err "  This is an $desc, which Free Harvest does not support."
            err "  Free Harvest needs an ESP32-S3, which can act as a USB device."
            exit 1
            ;;
    esac

    CHIP="$fam"; CHIP_DESC="$desc"
    say "  Chip:   $desc"
    if [[ -n "$flash" ]]; then
        say "  Flash:  $flash MB"
    else
        info "  Flash:  size not reported"
    fi
    if [[ -n "$psram" ]]; then
        say "  PSRAM:  $psram MB embedded (not used by Free Harvest)"
    fi
    [[ "$fam" == esp32s2 ]] && refuse_s2
    if [[ -z "$flash" ]]; then
        flash_menu
    else
        FLASH_MB="$flash"
    fi
    ask_yn "  Is that right?" y || board_menu
}

flash_menu() {
    say "  How much flash does the board have? (the N number: N16R8 = 16 MB)"
    say "    1) 16 MB   2) 8 MB   3) 4 MB"
    ask "  Flash [1-3]: "
    case "$REPLY" in
        1) FLASH_MB=16 ;;
        2) FLASH_MB=8 ;;
        3) FLASH_MB=4 ;;
        *) die "invalid selection." ;;
    esac
}

board_menu() {
    say
    say "Select your board:"
    say "  1) ESP32-S3, 16 MB flash  (DevKitC-1 N16R8 or N16R2: the recommended board)"
    say "  2) ESP32-S3, 8 MB flash   (DevKitC-1 N8R8, N8R2 or N8)"
    say "  3) ESP32-S3, 4 MB flash   (N4 or N4R2)"
    say "  4) ESP32-S2               (not supported by the current firmware)"
    say "  5) Classic ESP32          (WROOM-32, DevKitC-32)"
    say
    say "  PSRAM (the R number) doesn't matter: Free Harvest doesn't use it."
    ask "Board [1-5]: "
    case "$REPLY" in
        1) CHIP=esp32s3; FLASH_MB=16 ;;
        2) CHIP=esp32s3; FLASH_MB=8 ;;
        3) CHIP=esp32s3; FLASH_MB=4 ;;
        4) refuse_s2; CHIP=esp32s2; FLASH_MB=4 ;;
        5)
            err "The classic ESP32 will not work: it has no USB device controller, so it"
            err "cannot present itself to the dryer. You need an ESP32-S3."
            exit 1
            ;;
        *) die "invalid selection." ;;
    esac
    CHIP_DESC="$(chip_name "$CHIP") (chosen from the list)"
}

# refuse_s2: the S2 has a USB device controller, but this firmware's static
# RAM is about 58 KB more than the S2 has, so the build fails at the link.
refuse_s2() {
    [[ "$FH_ALLOW_S2" == 1 ]] && { info "  FH_ALLOW_S2=1: trying an ESP32-S2 build anyway (expect it to fail to link)."; return 0; }
    err "  The ESP32-S2 can't run the current Free Harvest firmware: it needs more RAM"
    err "  than the S2 has, so the build fails. Use an ESP32-S3 (an N16R8 DevKitC-1"
    err "  is the recommended board)."
    exit 1
}

choose_layout() {
    pt_for_flash "$FLASH_MB" \
        || die "Free Harvest needs at least 4 MB of flash; this board has ${FLASH_MB} MB."
    case "$CHIP" in
        esp32s3) BOOT_OFFSET=0x0 ;;
        esp32s2) BOOT_OFFSET=0x1000 ;;
        *) die "unsupported chip $CHIP." ;;
    esac
    if [[ "$FLASH_MB" -gt 16 ]]; then
        info "  ${FLASH_MB} MB flash: using the 16 MB layout (the rest is left unused)."
    fi
}

choose_source() {
    say
    say "Where should the firmware come from?"
    say "  1) Build it from this checkout   (uses ESP-IDF, or Docker if it isn't installed)"
    say "  2) Download the latest release   (ESP32-S3 only; checked against your flash size)"
    ask "Firmware [1-2, default: 1]: "
    case "${REPLY:-1}" in
        1) SOURCE=build ;;
        2) SOURCE=release ;;
        *) die "invalid selection." ;;
    esac
    if [[ "$SOURCE" == release && "$CHIP" != esp32s3 ]]; then
        die "releases are built for the ESP32-S3 only. Re-run and choose 1 to build for the $(chip_name "$CHIP")."
    fi
    if [[ "$SOURCE" == build ]]; then
        [[ -f "$REPO_DIR/CMakeLists.txt" && -f "$REPO_DIR/$PT_CSV" ]] \
            || die "building needs a full checkout of the Free Harvest repository (missing $REPO_DIR/$PT_CSV)."
        if command -v idf.py >/dev/null 2>&1; then
            BUILDER=local
            say "  Building with local ESP-IDF ($(idf.py --version 2>/dev/null | head -n1 || true))"
        else
            BUILDER=docker
            say "  ESP-IDF isn't set up in this shell; building in Docker ($IDF_IMAGE)."
            check_docker
        fi
    fi
}

# find_nvs_gen: which tool can make the NVS image. Sets NVS_GEN to a Python
# that has esp_idf_nvs_partition_gen (ESP-IDF's own), or "docker".
find_nvs_gen() {
    local py
    for py in python3 python; do
        if command -v "$py" >/dev/null 2>&1 && "$py" -c 'import esp_idf_nvs_partition_gen' >/dev/null 2>&1; then
            NVS_GEN="$py"
            return 0
        fi
    done
    if [[ "$BUILDER" == docker ]]; then
        NVS_GEN=docker
        return 0
    fi
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 \
        && docker image inspect "$IDF_IMAGE" >/dev/null 2>&1; then
        NVS_GEN=docker
        return 0
    fi
    return 1
}

ask_wifi() {
    local pass2 n
    [[ -n "$PORT" ]] || return 0
    say
    say "Wi-Fi"
    say "  The adapter can join your Wi-Fi the first time it starts, so you skip the"
    say "  setup hotspot. Only 2.4 GHz networks work; on a dual-band router, use the"
    say "  2.4 GHz name if it has its own."
    if ! find_nvs_gen; then
        info "  Pre-loading Wi-Fi needs ESP-IDF, Docker, or the esp-idf-nvs-partition-gen"
        info "  Python package (python3 -m pip install --user esp-idf-nvs-partition-gen)."
        say "  You'll set up Wi-Fi from the adapter's setup hotspot instead."
        return 0
    fi
    say "  Writing Wi-Fi settings replaces everything already saved on the adapter"
    say "  (Wi-Fi, control PIN, MQTT, recipes, logbook). A new board has nothing saved."
    if ! ask_yn "Pre-load Wi-Fi now?" y; then
        say "  Skipped. You'll set up Wi-Fi from the setup hotspot."
        return 0
    fi
    while true; do
        ask "  Wi-Fi name (SSID): "
        WIFI_SSID="$REPLY"
        n=$(byte_len "$WIFI_SSID")
        if [[ "$n" -lt 1 || "$n" -gt 32 ]]; then
            err "  The name must be 1 to 32 characters."
            continue
        fi
        break
    done
    while true; do
        ask_secret "  Wi-Fi password (hidden; Enter for an open network): "
        WIFI_PASS="$REPLY"
        REPLY=""
        if ! wifi_pass_ok "$WIFI_PASS"; then
            err "  A Wi-Fi password is 8 to 63 characters (or a 64-digit hex key)."
            continue
        fi
        if [[ -z "$WIFI_PASS" ]]; then
            ask_yn "  No password: is \"$WIFI_SSID\" an open network?" n || continue
            break
        fi
        ask_secret "  Type the password again: "
        pass2="$REPLY"
        REPLY=""
        if [[ "$pass2" != "$WIFI_PASS" ]]; then
            pass2=""
            err "  The passwords don't match. Try again."
            continue
        fi
        pass2=""
        break
    done
    WIFI_SET=1
}

fw_version() {
    grep -oE '"[0-9]+\.[0-9]+\.[0-9]+[^"]*"' "$REPO_DIR/main/hr_http.h" 2>/dev/null | head -n1 | tr -d '"' || true
}

summary() {
    say
    say "  Board:     ${CHIP_DESC:-$(chip_name "$CHIP")}"
    say "  Flash:     ${FLASH_MB} MB  (partition table: $PT_CSV)"
    if [[ -n "$PORT" ]]; then
        say "  Port:      $PORT${PORT_KIND:+ ($PORT_KIND)}"
    else
        say "  Port:      none (build only)"
    fi
    if [[ "$SOURCE" == build ]]; then
        if [[ "$BUILDER" == local ]]; then
            say "  Firmware:  build v$(fw_version) from this checkout (local ESP-IDF)"
        else
            say "  Firmware:  build v$(fw_version) from this checkout (Docker $IDF_IMAGE)"
        fi
    else
        say "  Firmware:  latest release from ${RELEASE_REPOS[*]}"
    fi
    if [[ "$WIFI_SET" == 1 ]]; then
        if [[ -n "$WIFI_PASS" ]]; then
            say "  Wi-Fi:     \"$WIFI_SSID\" (password set)"
        else
            say "  Wi-Fi:     \"$WIFI_SSID\" (open network)"
        fi
    elif [[ -n "$PORT" ]]; then
        say "  Wi-Fi:     set up later from the setup hotspot"
    fi
    say
    ask_yn "Continue?" n || abort
}

build_firmware() {
    local bdir="$REPO_DIR/build-flasher/$CHIP-${LAYOUT_MB}mb"
    local overlay="$bdir/sdkconfig.flasher"
    local args s f binlay
    say
    info "Building Free Harvest for $(chip_name "$CHIP"), $LAYOUT_MB MB layout..."

    # The checkout's own sdkconfig and build/ are left alone: this build has its
    # own directory and its own sdkconfig, made fresh each time from
    # sdkconfig.defaults plus the lines below (what tools/build-variants.sh sets).
    if [[ "$DRY_RUN" == 1 ]]; then
        say "  (would write $overlay: $LAYOUT_MB MB flash, $PT_CSV)"
    else
        mkdir -p "$bdir"
        rm -f "$bdir/sdkconfig"
        {
            printf 'CONFIG_IDF_TARGET="%s"\n' "$CHIP"
            for s in 4 8 16 32; do
                [[ "$s" == "$LAYOUT_MB" ]] || printf '# CONFIG_ESPTOOLPY_FLASHSIZE_%sMB is not set\n' "$s"
            done
            printf 'CONFIG_ESPTOOLPY_FLASHSIZE_%sMB=y\n' "$LAYOUT_MB"
            printf 'CONFIG_ESPTOOLPY_FLASHSIZE="%sMB"\n' "$LAYOUT_MB"
            printf 'CONFIG_PARTITION_TABLE_CUSTOM=y\n'
            printf 'CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="%s"\n' "$PT_CSV"
        } >"$overlay"
    fi

    args=(idf.py -C "$REPO_DIR" -B "$bdir"
        -D "IDF_TARGET=$CHIP"
        -D "SDKCONFIG=$bdir/sdkconfig"
        -D "SDKCONFIG_DEFAULTS=$REPO_DIR/sdkconfig.defaults;$overlay"
        build)
    if [[ "$BUILDER" == local ]]; then
        run "${args[@]}" || die "the build failed (see above). Nothing was flashed."
    else
        ensure_image
        # Same path inside the container as outside, as your own user; the
        # container is removed when it exits.
        run docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
            -v "$REPO_DIR:$REPO_DIR" -w "$REPO_DIR" "$IDF_IMAGE" "${args[@]}" \
            || die "the build failed (see above). Nothing was flashed."
    fi

    FW_DIR="$bdir"
    FW_BOOT="$bdir/bootloader/bootloader.bin"
    FW_PT="$bdir/partition_table/partition-table.bin"
    FW_OTA="$bdir/ota_data_initial.bin"
    FW_APP="$bdir/hr_wifi_adapter.bin"
    FW_LABEL="Free Harvest v$(fw_version) (built from this checkout)"

    read -r L_NVS_OFF L_NVS_SIZE L_OTADATA_OFF L_APP_OFF L_END <<<"$(layout_from_csv "$REPO_DIR/$PT_CSV" || true)"
    [[ -n "$L_END" ]] || die "couldn't read $PT_CSV."
    [[ "$DRY_RUN" == 1 ]] && return 0

    for f in "$FW_BOOT" "$FW_PT" "$FW_OTA" "$FW_APP"; do
        [[ -f "$f" ]] || die "the build finished but $f is missing."
    done
    # The compiled table must be the one we asked for.
    binlay=$(layout_from_bin "$FW_PT") || die "couldn't read the built partition table."
    [[ "$binlay" == "$L_NVS_OFF $L_NVS_SIZE $L_OTADATA_OFF $L_APP_OFF $L_END" ]] \
        || die "the built partition table doesn't match $PT_CSV. Nothing was flashed."
    # And idf.py's own flash offsets must agree with ours.
    [[ -f "$bdir/flash_args" ]] && check_flash_args "$bdir/flash_args"
    ok "  Build finished: $bdir"
}

# check_flash_args FILE: compare idf.py's offsets with the ones we will use.
check_flash_args() {
    local off file want
    while read -r off file; do
        [[ "$off" == 0x* ]] || continue
        case "$file" in
            bootloader/bootloader.bin) want=$BOOT_OFFSET ;;
            partition_table/partition-table.bin) want=$PT_OFFSET ;;
            ota_data_initial.bin) want=$(hex "$L_OTADATA_OFF") ;;
            hr_wifi_adapter.bin) want=$(hex "$L_APP_OFF") ;;
            *) continue ;;
        esac
        [[ $((off)) -eq $((want)) ]] \
            || die "idf.py puts $file at $off, but this script would use $want. Nothing was flashed."
    done <"$1"
}

default_release_repos() {
    local url slug
    url=$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null || true)
    slug=$(printf '%s\n' "$url" | sed -nE 's#^(https://github\.com/|git@github\.com:)([^/]+/[^/]+)$#\2#p' | sed 's/\.git$//')
    RELEASE_REPOS=()
    [[ -n "$slug" ]] && RELEASE_REPOS+=("$slug")
    [[ "$slug" == "$UPSTREAM_REPO" ]] || RELEASE_REPOS+=("$UPSTREAM_REPO")
}

asset_field() {  # asset_field JSON NAME FIELD
    jq -r --arg n "$2" --arg f "$3" '[.assets[]? | select(.name == $n) | .[$f] // empty][0] // empty' <<<"$1"
}

download_release() {
    local repo json="" tag="" name url digest dir want got sums_url sums="" found=0 missing lay need_mb
    local unverified=()
    command -v curl >/dev/null 2>&1 || die "curl is needed to download a release."
    command -v jq >/dev/null 2>&1 || die "jq is needed to read the release list (install the jq package)."
    say
    for repo in "${RELEASE_REPOS[@]}"; do
        info "Looking for the latest release of $repo..."
        if ! json=$(curl -fsSL -H "Accept: application/vnd.github+json" -H "User-Agent: $USER_AGENT" \
                "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null); then
            say "  $repo has no releases."
            continue
        fi
        tag=$(jq -r '.tag_name // empty' <<<"$json" 2>/dev/null || true)
        missing=0
        for name in $RELEASE_FILES; do
            [[ -n "$(asset_field "$json" "$name" browser_download_url 2>/dev/null || true)" ]] || missing=1
        done
        if [[ -z "$tag" || "$missing" == 1 ]]; then
            say "  $repo's latest release has no flashable files."
            continue
        fi
        found=1
        break
    done
    [[ "$found" == 1 ]] || die "no release with firmware files was found. Re-run and choose 1 to build from source."

    ok "  Found $repo $tag"
    dir="$REPO_DIR/build-flasher/release-${tag//[^A-Za-z0-9._-]/_}"
    FW_DIR="$dir"
    FW_BOOT="$dir/bootloader.bin"
    FW_PT="$dir/partition-table.bin"
    FW_OTA="$dir/ota_data_initial.bin"
    FW_APP="$dir/hr_wifi_adapter.bin"
    FW_LABEL="Free Harvest $tag (release from $repo)"
    sums_url=$(jq -r '[.assets[]? | select(.name | test("^(SHA256SUMS|sha256sums\\.txt|checksums\\.txt)$")) | .browser_download_url][0] // empty' <<<"$json")

    if [[ "$DRY_RUN" == 1 ]]; then
        for name in $RELEASE_FILES; do
            run curl -fL --retry 3 -H "User-Agent: $USER_AGENT" -o "$dir/$name" \
                "$(asset_field "$json" "$name" browser_download_url)"
        done
        # The release's layout is only known once it is downloaded; releases
        # are built from sdkconfig.defaults, i.e. partitions.csv.
        read -r L_NVS_OFF L_NVS_SIZE L_OTADATA_OFF L_APP_OFF L_END <<<"$(layout_from_csv "$REPO_DIR/partitions.csv" 2>/dev/null || echo "36864 24576 61440 131072 7471104")"
        return 0
    fi

    mkdir -p "$dir"
    if [[ -n "$sums_url" ]]; then
        sums=$(curl -fsSL -H "User-Agent: $USER_AGENT" "$sums_url") || die "couldn't download the checksum file."
    fi
    for name in $RELEASE_FILES; do
        url=$(asset_field "$json" "$name" browser_download_url)
        digest=$(asset_field "$json" "$name" digest)
        say "  Downloading $name..."
        curl -fsSL --retry 3 -H "User-Agent: $USER_AGENT" -o "$dir/$name" "$url" || die "download of $name failed."
        want=""
        if [[ "$digest" == sha256:* ]]; then
            want="${digest#sha256:}"
        elif [[ -n "$sums" ]]; then
            want=$(awk -v n="$name" '{f = $2; sub(/^\*/, "", f)} f == n {print $1; exit}' <<<"$sums")
        fi
        if [[ -z "$want" ]]; then
            unverified+=("$name")
            continue
        fi
        got=$(sha256_of "$dir/$name")
        if [[ "$(printf '%s' "$want" | tr 'A-F' 'a-f')" != "$got" ]]; then
            rm -f "$dir/$name"
            die "$name doesn't match its published SHA-256 checksum. It was deleted; nothing was flashed."
        fi
    done
    if [[ ${#unverified[@]} -gt 0 ]]; then
        info "  No checksum is published for: ${unverified[*]}"
        ask_yn "  Flash them anyway?" n || abort
    else
        ok "  All files match their published SHA-256 checksums."
    fi

    lay=$(layout_from_bin "$FW_PT") || die "the release's partition table couldn't be read."
    read -r L_NVS_OFF L_NVS_SIZE L_OTADATA_OFF L_APP_OFF L_END <<<"$lay"
    need_mb=$(( (L_END + 1048575) / 1048576 ))
    if [[ "$L_END" -gt $((FLASH_MB * 1048576)) ]]; then
        die "this release is laid out for ${need_mb} MB of flash, but the board has ${FLASH_MB} MB. Re-run and choose 1 to build for your board."
    fi
    if [[ "$need_mb" -lt "$LAYOUT_MB" ]]; then
        info "  This release uses ${need_mb} MB of your ${FLASH_MB} MB flash. It should work, but"
        info "  that combination is untested; building from source (option 1) uses all of it."
        ask_yn "  Use the release anyway?" n || abort
    fi
}

check_images() {
    local want f id
    [[ "$DRY_RUN" == 1 ]] && return 0
    want=$(chip_image_id "$CHIP")
    for f in "$FW_BOOT" "$FW_APP"; do
        id=$(image_chip_id "$f")
        if [[ "$id" != "$want" ]]; then
            die "$(basename "$f") is not an $(chip_name "$CHIP") image (chip id ${id:-none}, expected $want). Nothing was flashed."
        fi
    done
}

# make_nvs_image: write the Wi-Fi NVS image into a private temp dir. The CSV
# goes through a pipe; only the binary image touches the disk, mode 600, and
# it is deleted right after flashing (and by the EXIT trap on any failure).
make_nvs_image() {
    local size out gen
    size=$(hex "$L_NVS_SIZE")
    if [[ "$DRY_RUN" == 1 ]]; then
        if [[ "$NVS_GEN" == docker ]]; then gen="docker run --rm -i $IDF_IMAGE python"; else gen="$NVS_GEN"; fi
        printf '%s[dry-run]%s (Wi-Fi settings on stdin) | %s -m esp_idf_nvs_partition_gen generate /dev/stdin <temp dir>/nvs.bin %s\n' \
            "$BLUE" "$NC" "$gen" "$size"
        NVS_BIN="<temp dir>/nvs.bin"
        return 0
    fi
    SECRET_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/free-harvest-nvs.XXXXXX")
    chmod 700 "$SECRET_DIR"
    NVS_BIN="$SECRET_DIR/nvs.bin"
    if [[ "$NVS_GEN" == docker ]]; then
        out=$(nvs_csv | docker run --rm -i -u "$(id -u):$(id -g)" -e HOME=/tmp \
            -v "$SECRET_DIR:$SECRET_DIR" "$IDF_IMAGE" \
            python -m esp_idf_nvs_partition_gen generate /dev/stdin "$NVS_BIN" "$size" 2>&1) || {
            printf '%s\n' "$out" | tail -n 5 >&2
            die "couldn't make the Wi-Fi image. Nothing was flashed."
        }
    else
        out=$( (umask 077 && nvs_csv | "$NVS_GEN" -m esp_idf_nvs_partition_gen generate /dev/stdin "$NVS_BIN" "$size") 2>&1) || {
            printf '%s\n' "$out" | tail -n 5 >&2
            die "couldn't make the Wi-Fi image. Nothing was flashed."
        }
    fi
    [[ -f "$NVS_BIN" ]] || die "the Wi-Fi image was not created. Nothing was flashed."
    chmod 600 "$NVS_BIN"
    # The image holds the password now; the variable is no longer needed.
    WIFI_PASS=""
}

flash_board() {
    local args
    say
    if [[ -z "$PORT" ]]; then
        ok "Firmware ready in $FW_DIR"
        say "  Plug in the board and run this script again to flash it, or by hand:"
        say "    esptool --chip $CHIP -p PORT -b $BAUD write-flash $BOOT_OFFSET $FW_BOOT $PT_OFFSET $FW_PT $(hex "$L_OTADATA_OFF") $FW_OTA $(hex "$L_APP_OFF") $FW_APP"
        return 0
    fi

    say "About to write $FW_LABEL to:"
    say "  Chip:   ${CHIP_DESC:-$(chip_name "$CHIP")}"
    say "  Port:   $PORT"
    say "  Flash:  ${FLASH_MB} MB ($PT_CSV)"
    say
    if ask_yn "Erase the whole chip first? Clears saved settings, recipes, logbook and capture history" n; then
        ask_yn "Really erase everything on the $(chip_name "$CHIP") at $PORT (${FLASH_MB} MB)?" n || abort
        info "Erasing $PORT..."
        run esptool_run --chip "$CHIP" -p "$PORT" -b "$BAUD" "$(esp_cmd erase-flash)"
    fi
    ask_yn "Flash the $(chip_name "$CHIP") on $PORT (${FLASH_MB} MB) now?" n || abort

    args=("$BOOT_OFFSET" "$FW_BOOT"
        "$PT_OFFSET" "$FW_PT"
        "$(hex "$L_OTADATA_OFF")" "$FW_OTA"
        "$(hex "$L_APP_OFF")" "$FW_APP")
    if [[ "$WIFI_SET" == 1 ]]; then
        make_nvs_image
        args+=("$(hex "$L_NVS_OFF")" "$NVS_BIN")
    fi
    info "Flashing $PORT..."
    run esptool_run --chip "$CHIP" -p "$PORT" -b "$BAUD" "$(esp_cmd write-flash)" "${args[@]}"
    if [[ -n "$SECRET_DIR" ]]; then
        rm -rf "$SECRET_DIR"
        SECRET_DIR=""
    fi
    [[ "$DRY_RUN" == 1 ]] || ok "Flash complete!"
}

# watch_for_ip: read the board's console (UART, 115200) for the address it
# gets after joining the pre-loaded network.
ADAPTER_IP=""
JOIN_FAILED=0
watch_for_ip() {
    local line end
    [[ "$DRY_RUN" == 1 || -z "$PORT" || "$WIFI_SET" != 1 || "$ESPTOOL_DOCKER" == 1 ]] && return 0
    say
    info "Waiting up to ${FH_SERIAL_WAIT}s for the adapter to join \"$WIFI_SSID\"..."
    if [[ "$(uname -s)" == "Darwin" ]]; then
        stty -f "$PORT" 115200 raw -echo 2>/dev/null || true
    else
        stty -F "$PORT" 115200 raw -echo 2>/dev/null || true
    fi
    exec 3<"$PORT" || return 0
    end=$((SECONDS + FH_SERIAL_WAIT))
    while [[ $SECONDS -lt $end ]]; do
        if IFS= read -r -t 2 line <&3; then
            case "$line" in
                *"connected, ip "*)
                    ADAPTER_IP="${line##*connected, ip }"
                    ADAPTER_IP="${ADAPTER_IP%%[!0-9.]*}"
                    break
                    ;;
                *"join failed"*) JOIN_FAILED=1 ;;
            esac
        elif [[ ! -c "$PORT" ]]; then
            break   # a plain file (tests): nothing more will arrive
        fi
    done
    exec 3<&-
}

hotspot_steps() {
    say "     Within 5 minutes of power-up, join the Wi-Fi network HR-Adapter-Setup"
    say "     from your phone. The setup page opens by itself (or browse to"
    say "     http://192.168.4.1). Pick your network and enter its password; the page"
    say "     then shows the adapter's new address."
}

next_steps() {
    say
    if [[ "$DRY_RUN" == 1 ]]; then
        ok "Dry run finished. Nothing was built, downloaded, erased or flashed."
        return 0
    fi
    [[ -n "$PORT" ]] || return 0
    say "Next steps:"
    say "  1. Unplug the board from this computer."
    say "  2. Plug the board's USB port (on a DevKitC-1, the socket labelled USB, not"
    say "     UART) into the freeze dryer's USB-A port. Within about 15 seconds the"
    say "     dot in the app's header turns green."
    if [[ -n "$ADAPTER_IP" ]]; then
        ok "  3. The adapter joined your Wi-Fi. Open:  http://$ADAPTER_IP/"
        say "     Bookmark it. A DHCP reservation in your router keeps it from changing."
    elif [[ "$WIFI_SET" == 1 ]]; then
        if [[ "$JOIN_FAILED" == 1 ]]; then
            err "  3. The adapter couldn't join \"$WIFI_SSID\" (wrong password, or not 2.4 GHz?)."
        else
            say "  3. The adapter's address didn't show up here in time."
        fi
        say "     Look for it in your router's list of connected devices. If it isn't"
        say "     there, use the setup hotspot:"
        hotspot_steps
    else
        say "  3. Set up Wi-Fi:"
        hotspot_steps
    fi
    say "  Then check Settings > About shows the version you just installed."
}

offer_image_cleanup() {
    [[ "$PULLED_IMAGE" == 1 ]] || return 0
    say
    if ask_yn "Remove the ESP-IDF Docker image this script downloaded ($IDF_IMAGE)? Keep it to build again faster" n; then
        docker rmi "$IDF_IMAGE" >/dev/null && ok "  Removed $IDF_IMAGE."
    fi
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) DRY_RUN=1; shift ;;
            --port)
                [[ -n "${2:-}" ]] || { usage; die "--port needs a value."; }
                PORT="$2"; shift 2 ;;
            --repo)
                [[ "${2:-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { usage; die "--repo needs OWNER/NAME."; }
                RELEASE_REPOS=("$2"); shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) usage; die "unknown option: $1" ;;
        esac
    done
    [[ ${#RELEASE_REPOS[@]} -gt 0 ]] || default_release_repos

    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP

    say "${BLUE}==== Free Harvest Flasher ====${NC}"
    [[ "$DRY_RUN" == 1 ]] && info "Dry run: commands are shown, not run."
    say

    pick_port
    if [[ -n "$PORT" ]]; then
        setup_esptool
        warn_native_port
        detect_board
    else
        board_menu
    fi
    choose_layout
    choose_source
    ask_wifi
    summary

    if [[ "$SOURCE" == build ]]; then
        build_firmware
    else
        download_release
    fi
    check_images
    flash_board
    watch_for_ip
    next_steps
    offer_image_cleanup
    say
    ok "Done."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
