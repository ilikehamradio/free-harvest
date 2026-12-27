#!/usr/bin/env bash
# Free Harvest installer
#
# Puts Free Harvest on an ESP32-S3 board plugged into this computer: finds the
# board, downloads the latest release, sets up Wi-Fi and installs it.
#
#   bash install.sh             that's all most people need
#   bash install.sh --help      options for building from source and so on
#
# Supported: ESP32-S3 with 4 MB of flash or more.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$SCRIPT_DIR"

IDF_IMAGE="espressif/idf:v6.0.1"
RELEASE_REPO="ilikehamradio/free-harvest"
BAUD=460800
USER_AGENT="free-harvest-installer"
# The partition table always sits at 0x8000 (CONFIG_PARTITION_TABLE_OFFSET).
PT_OFFSET=0x8000
# Release files, in write-flash order. A release may carry one set per flash
# size (bootloader-16mb.bin) or a single unsized set (bootloader.bin).
RELEASE_FILES="bootloader.bin partition-table.bin ota_data_initial.bin hr_wifi_adapter.bin"

# Test hooks (the test harness points these at fake devices).
FH_DEV_GLOBS="${FH_DEV_GLOBS:-/dev/ttyUSB* /dev/ttyACM* /dev/cu.usbserial* /dev/cu.SLAB_USBtoUART* /dev/cu.wchusbserial* /dev/cu.usbmodem*}"
FH_SYSFS="${FH_SYSFS:-/sys}"
FH_SERIAL_WAIT="${FH_SERIAL_WAIT:-60}"

DRY_RUN=0
ERASE=0
PORT=""
PORT_KIND=""

# Board
CHIP=""          # esp32s3
FLASH_MB=""
PT_CSV=""
LAYOUT_MB=""
BOOT_OFFSET=""

# Firmware
SOURCE=""        # release | build; asked if not given
BUILDER=""       # local | docker
FW_BOOT="" FW_PT="" FW_OTA="" FW_APP=""
FW_LABEL=""
ESPTOOL=()
ESPTOOL_MAJOR=5
# esptool and the Wi-Fi image maker go here when this computer lacks them.
VENV="$REPO_DIR/build-flasher/venv"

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
abort() { say "Aborted. Nothing was installed."; exit 0; }

disclaimer() {
    say
    info "USE AT YOUR OWN RISK. This is unofficial software, not made or supported by"
    info "Harvest Right, and it comes with no warranty. It can control your freeze dryer."
    info "You are responsible for your machine, your food and your safety."
    say
}

usage() {
    cat <<'EOF'
Usage: bash install.sh [options]

Plug the board's UART port into this computer, then run it with no options.

  --erase          Wipe the whole board first (settings, recipes, logbook).
  --download       Use the ready-made firmware, without asking.
  --build          Build the firmware from this folder, without asking. Needs
                   ESP-IDF or Docker (a several GB download).
  --port PORT      Serial port to use, e.g. /dev/ttyUSB0 or /dev/cu.usbserial-1
  --repo OWNER/NAME
                   GitHub repository to download releases from. Default:
                   ilikehamradio/free-harvest.
  --dry-run        Show the build, download, erase and flash commands instead
                   of running them. The board is still read.
  -h, --help       Show this help.

Use at your own risk. Not affiliated with Harvest Right.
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
        die "no answer (input closed). Nothing was installed."
    fi
}

# ask_secret PROMPT: like ask, without echoing what is typed.
ask_secret() {
    REPLY=""
    printf '%s' "$1"
    if ! IFS= read -rs REPLY; then
        printf '\n'
        die "no answer (input closed). Nothing was installed."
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
        *) echo -1 ;;
    esac
}

chip_name() {
    case "$1" in
        esp32s3) echo "ESP32-S3" ;;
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

# has_nvs_gen PYTHON: does it have ESP-IDF's settings-image maker?
has_nvs_gen() { "$1" -c 'import esp_idf_nvs_partition_gen' >/dev/null 2>&1; }

# setup_tools: use the esptool and image maker already installed, or put both
# in a private folder. Nothing is installed system-wide.
setup_tools() {
    if find_esptool && command -v python3 >/dev/null 2>&1 && has_nvs_gen python3; then
        NVS_GEN=python3
        return 0
    fi
    command -v python3 >/dev/null 2>&1 \
        || die "Python 3 is needed. Install it from your package manager or https://www.python.org/downloads/ and run this again."
    if ! has_nvs_gen "$VENV/bin/python" || ! "$VENV/bin/python" -c 'import esptool' >/dev/null 2>&1; then
        info "Getting the install tools (first time only)..."
        mkdir -p "$(dirname "$VENV")"
        if ! python3 -m venv "$VENV" >/dev/null 2>&1; then
            err "  Python's venv module is missing."
            say "  On Ubuntu, Debian or Raspberry Pi:  sudo apt install python3-venv"
            say "  Then run this again."
            exit 1
        fi
        "$VENV/bin/python" -m pip install -q --disable-pip-version-check \
            'esptool>=5,<6' 'esp-idf-nvs-partition-gen<1' \
            || die "couldn't download the install tools. Check your internet connection and run this again."
    fi
    ESPTOOL=("$VENV/bin/python" -m esptool)
    ESPTOOL_MAJOR=5
    NVS_GEN="$VENV/bin/python"
}

# ---------------------------------------------------------------------------
# Docker
# ---------------------------------------------------------------------------

check_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        err "Neither ESP-IDF (idf.py) nor Docker was found."
        say "  Install Docker: https://docs.docker.com/get-docker/"
        say "  Or ESP-IDF:     https://docs.espressif.com/projects/esp-idf/en/stable/esp32s3/get-started/"
        say "  Or run this again and choose the ready-made firmware."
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
    say "  To free the space later:  docker rmi $IDF_IMAGE"
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

pick_port() {
    local p g i kind tag
    local ports kinds uart
    if [[ -n "$PORT" ]]; then
        [[ -e "$PORT" ]] || die "port $PORT does not exist."
        PORT_KIND=$(port_kind "$PORT")
        check_port_access
        return 0
    fi
    while true; do
        ports=(); kinds=(); uart=()
        info "Looking for the board..."
        for g in $FH_DEV_GLOBS; do
            for p in $g; do
                [[ -e "$p" ]] || continue
                ports+=("$p")
                kind=$(port_kind "$p")
                kinds+=("$kind")
                [[ "$kind" == uart ]] && uart+=("$p")
            done
        done
        [[ ${#ports[@]} -gt 0 ]] && break
        err "  No board found."
        say "  Plug the socket labelled UART (or COM) into this computer. If it is"
        say "  plugged in already, try another cable: some only charge."
        ask "  Press Enter to look again, or Ctrl+C to stop: "
    done

    if [[ ${#uart[@]} -eq 1 ]]; then
        PORT="${uart[0]}"
    elif [[ ${#ports[@]} -eq 1 ]]; then
        PORT="${ports[0]}"
    else
        say "  More than one device is plugged in. Which is the board?"
        for i in "${!ports[@]}"; do
            case "${kinds[$i]}" in
                uart) tag="  <- looks right" ;;
                native) tag="  (the socket for the dryer, not this one)" ;;
                *) tag="" ;;
            esac
            say "    $((i + 1))) ${ports[$i]}$tag"
        done
        ask "  Number [1-${#ports[@]}]: "
        if ! [[ "$REPLY" =~ ^[0-9]+$ ]] || [[ "$REPLY" -lt 1 || "$REPLY" -gt ${#ports[@]} ]]; then
            die "invalid selection."
        fi
        PORT="${ports[$((REPLY - 1))]}"
    fi
    PORT_KIND=$(port_kind "$PORT")
    check_port_access
}

check_port_access() {
    [[ -r "$PORT" && -w "$PORT" ]] && return 0
    err "  This computer won't let you use $PORT yet."
    if [[ "$(uname -s)" == "Linux" ]]; then
        say "  Run this, then log out and back in, and start again:"
        say "    sudo usermod -aG $(stat -c %G "$PORT" 2>/dev/null || echo dialout) \$USER"
    fi
    exit 1
}

warn_native_port() {
    [[ "$PORT_KIND" == native ]] || return 0
    info "  The cable looks to be in the socket labelled USB. That one is for the dryer."
    say "  Move it to the socket labelled UART (or COM) and run this again."
    ask_yn "  Only one socket on your board? Use it anyway" n || abort
}

detect_board() {
    local out parsed fam desc flash
    while true; do
        out=$("${ESPTOOL[@]}" -p "$PORT" "$(esp_cmd flash-id)" 2>&1 || true)
        parsed=$(parse_chip_info "$out")
        IFS='|' read -r fam desc flash _ <<<"$parsed"
        [[ -n "$fam" ]] && break
        err "  Couldn't talk to the board on $PORT."
        say "  Hold BOOT, tap RESET (EN), release BOOT, then try again."
        ask "  Press Enter to try again, or Ctrl+C to stop: "
    done

    if [[ "$fam" != esp32s3 ]]; then
        err "  This board is an $desc. It will not work with Free Harvest."
        err "  You need an ESP32-S3; the N16R8 DevKitC-1 is the recommended one."
        exit 1
    fi
    CHIP="$fam"
    if [[ -n "$flash" ]]; then FLASH_MB="$flash"; else flash_menu; fi
    ok "  Found an ESP32-S3 with $FLASH_MB MB on $PORT"
}

flash_menu() {
    say "  The board didn't report its flash size. (N16R8 on the label = 16 MB)"
    say "    1) 16 MB   2) 8 MB   3) 4 MB"
    ask "  Flash [1-3]: "
    case "$REPLY" in
        1) FLASH_MB=16 ;;
        2) FLASH_MB=8 ;;
        3) FLASH_MB=4 ;;
        *) die "invalid selection." ;;
    esac
}

choose_layout() {
    pt_for_flash "$FLASH_MB" \
        || die "Free Harvest needs at least 4 MB of flash; this board has ${FLASH_MB} MB."
    BOOT_OFFSET=0x0
}

choose_source() {
    if [[ -z "$SOURCE" ]]; then
        say
        say "Which firmware?"
        say "  1) Ready-made, from github.com/$RELEASE_REPO  (recommended)"
        say "  2) Build it from the source code in this folder  (slow; needs Docker or ESP-IDF)"
        while true; do
            ask "  Choose 1 or 2 [1]: "
            case "${REPLY:-1}" in
                1) SOURCE=release; break ;;
                2) SOURCE=build; break ;;
                *) err "  Please type 1 or 2." ;;
            esac
        done
    fi
    [[ "$SOURCE" != build ]] || check_build_tools
}

check_build_tools() {
    [[ -f "$REPO_DIR/CMakeLists.txt" && -f "$REPO_DIR/$PT_CSV" ]] \
        || die "building needs a full copy of the Free Harvest repository (missing $REPO_DIR/$PT_CSV)."
    if command -v idf.py >/dev/null 2>&1; then
        BUILDER=local
    else
        BUILDER=docker
        check_docker
    fi
}

ask_wifi() {
    local n
    say
    say "Wi-Fi (2.4 GHz only)"
    if ! ask_yn "  Set it up now? This clears any settings already saved on the board" y; then
        return 0
    fi
    while true; do
        ask "  Wi-Fi name: "
        WIFI_SSID="$REPLY"
        n=$(byte_len "$WIFI_SSID")
        [[ "$n" -ge 1 && "$n" -le 32 ]] && break
        err "  The name must be 1 to 32 characters."
    done
    while true; do
        ask_secret "  Wi-Fi password (hidden as you type): "
        WIFI_PASS="$REPLY"
        REPLY=""
        if ! wifi_pass_ok "$WIFI_PASS"; then
            err "  A Wi-Fi password is 8 to 63 characters. Try again."
            continue
        fi
        [[ -n "$WIFI_PASS" ]] && break
        ask_yn "  No password: is \"$WIFI_SSID\" an open network?" n && break
    done
    WIFI_SET=1
}

fw_version() {
    grep -oE '"[0-9]+\.[0-9]+\.[0-9]+[^"]*"' "$REPO_DIR/main/hr_http.h" 2>/dev/null | head -n1 | tr -d '"' || true
}

summary() {
    say
    if [[ "$SOURCE" == build ]]; then
        say "  Installing:  Free Harvest v$(fw_version), built from this folder"
    else
        say "  Installing:  the latest Free Harvest release"
    fi
    say "  Board:       ESP32-S3, ${FLASH_MB} MB, on $PORT"
    if [[ "$WIFI_SET" == 1 ]]; then
        say "  Wi-Fi:       \"$WIFI_SSID\""
    else
        say "  Wi-Fi:       set up later from your phone"
    fi
    [[ "$ERASE" == 1 ]] && err "  Erase:       everything on the board will be wiped first"
    say
    ask_yn "Install now, at your own risk?" y || abort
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
        run "${args[@]}" || die "the build failed (see above). Nothing was installed."
    else
        ensure_image
        # Same path inside the container as outside, as your own user; the
        # container is removed when it exits.
        run docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
            -v "$REPO_DIR:$REPO_DIR" -w "$REPO_DIR" "$IDF_IMAGE" "${args[@]}" \
            || die "the build failed (see above). Nothing was installed."
    fi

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
        || die "the built partition table doesn't match $PT_CSV. Nothing was installed."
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
            || die "idf.py puts $file at $off, but this script would use $want. Nothing was installed."
    done <"$1"
}

asset_field() {  # asset_field JSON NAME FIELD
    json_get "$1" 'next((a.get(sys.argv[2]) for a in d.get("assets", []) if a.get("name") == sys.argv[1]), None)' "$2" "$3"
}

# release_asset JSON NAME: the name this release uses for NAME on this board, or
# nothing if it has neither a file for the flash size nor an unsized one.
release_asset() {
    local n
    for n in "${2%.bin}-${LAYOUT_MB}mb.bin" "$2"; do
        if [[ -n "$(asset_field "$1" "$n" browser_download_url)" ]]; then
            echo "$n"
            return 0
        fi
    done
}

# json_get JSON EXPR ARGS...: evaluate a Python expression over the parsed
# JSON (as d). Prints nothing if it is missing or the JSON is bad.
json_get() {
    local json="$1" expr="$2"
    shift 2
    printf '%s' "$json" | python3 -c "import json, sys
d = json.load(sys.stdin)
v = $expr
print(v if v is not None else '')" "$@" 2>/dev/null || true
}

download_release() {
    local repo="$RELEASE_REPO" json tag name asset url digest dir got missing lay need_mb
    command -v curl >/dev/null 2>&1 || die "curl is needed to download a release."
    say
    info "Looking for the latest release of $repo..."
    json=$(curl -fsSL -H "Accept: application/vnd.github+json" -H "User-Agent: $USER_AGENT" \
        "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null) \
        || die "couldn't get a release of $repo. Check your internet connection, or run this again and build from source."
    tag=$(json_get "$json" 'd.get("tag_name")')
    missing=0
    for name in $RELEASE_FILES; do
        [[ -n "$(release_asset "$json" "$name")" ]] || missing=1
    done
    [[ -n "$tag" && "$missing" == 0 ]] || die "the latest release of $repo has no firmware for this board. Run this again and build from source."

    ok "  Found $repo $tag"
    dir="$REPO_DIR/build-flasher/release-${tag//[^A-Za-z0-9._-]/_}"
    FW_BOOT="$dir/bootloader.bin"
    FW_PT="$dir/partition-table.bin"
    FW_OTA="$dir/ota_data_initial.bin"
    FW_APP="$dir/hr_wifi_adapter.bin"
    FW_LABEL="Free Harvest $tag (release from $repo)"

    if [[ "$DRY_RUN" == 1 ]]; then
        for name in $RELEASE_FILES; do
            run curl -fL --retry 3 -H "User-Agent: $USER_AGENT" -o "$dir/$name" \
                "$(asset_field "$json" "$(release_asset "$json" "$name")" browser_download_url)"
        done
        # The release's layout is only known once it is downloaded, but these
        # offsets are the same in every layout.
        read -r L_NVS_OFF L_NVS_SIZE L_OTADATA_OFF L_APP_OFF L_END <<<"$(layout_from_csv "$REPO_DIR/partitions.csv" 2>/dev/null || echo "36864 24576 61440 131072 7471104")"
        return 0
    fi

    mkdir -p "$dir"
    for name in $RELEASE_FILES; do
        asset=$(release_asset "$json" "$name")
        url=$(asset_field "$json" "$asset" browser_download_url)
        digest=$(asset_field "$json" "$asset" digest)
        say "  Downloading $asset..."
        curl -fsSL --retry 3 -H "User-Agent: $USER_AGENT" -o "$dir/$name" "$url" || die "download of $name failed."
        if [[ "$digest" != sha256:* ]]; then
            rm -f "$dir/$name"
            die "$name has no published checksum, so it can't be checked. Nothing was installed."
        fi
        got=$(sha256_of "$dir/$name")
        if [[ "${digest#sha256:}" != "$got" ]]; then
            rm -f "$dir/$name"
            die "$name doesn't match its published SHA-256 checksum. It was deleted; nothing was installed."
        fi
    done
    ok "  Downloaded and checked."

    lay=$(layout_from_bin "$FW_PT") || die "the release's partition table couldn't be read."
    read -r L_NVS_OFF L_NVS_SIZE L_OTADATA_OFF L_APP_OFF L_END <<<"$lay"
    need_mb=$(( (L_END + 1048575) / 1048576 ))
    if [[ "$L_END" -gt $((FLASH_MB * 1048576)) ]]; then
        die "this release is laid out for ${need_mb} MB of flash, but the board has ${FLASH_MB} MB. Run this again and build from source for your board."
    fi
}

check_images() {
    local want f id
    [[ "$DRY_RUN" == 1 ]] && return 0
    want=$(chip_image_id "$CHIP")
    for f in "$FW_BOOT" "$FW_APP"; do
        id=$(image_chip_id "$f")
        if [[ "$id" != "$want" ]]; then
            die "$(basename "$f") is not an $(chip_name "$CHIP") image (chip id ${id:-none}, expected $want). Nothing was installed."
        fi
    done
}

# make_nvs_image: write the Wi-Fi NVS image into a private temp dir. The CSV
# goes through a pipe; only the binary image touches the disk, mode 600, and
# it is deleted right after flashing (and by the EXIT trap on any failure).
make_nvs_image() {
    local size out
    size=$(hex "$L_NVS_SIZE")
    if [[ "$DRY_RUN" == 1 ]]; then
        printf '%s[dry-run]%s (Wi-Fi settings on stdin) | %s -m esp_idf_nvs_partition_gen generate /dev/stdin <temp dir>/nvs.bin %s\n' \
            "$BLUE" "$NC" "$NVS_GEN" "$size"
        NVS_BIN="<temp dir>/nvs.bin"
        return 0
    fi
    SECRET_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/free-harvest-nvs.XXXXXX")
    chmod 700 "$SECRET_DIR"
    NVS_BIN="$SECRET_DIR/nvs.bin"
    out=$( (umask 077 && nvs_csv | "$NVS_GEN" -m esp_idf_nvs_partition_gen generate /dev/stdin "$NVS_BIN" "$size") 2>&1) || {
        printf '%s\n' "$out" | tail -n 5 >&2
        die "couldn't make the Wi-Fi settings. Nothing was installed."
    }
    [[ -f "$NVS_BIN" ]] || die "the Wi-Fi image was not created. Nothing was installed."
    chmod 600 "$NVS_BIN"
    # The image holds the password now; the variable is no longer needed.
    WIFI_PASS=""
}

flash_board() {
    local args
    args=("$BOOT_OFFSET" "$FW_BOOT"
        "$PT_OFFSET" "$FW_PT"
        "$(hex "$L_OTADATA_OFF")" "$FW_OTA"
        "$(hex "$L_APP_OFF")" "$FW_APP")
    if [[ "$WIFI_SET" == 1 ]]; then
        make_nvs_image
        args+=("$(hex "$L_NVS_OFF")" "$NVS_BIN")
    fi
    # Everything is ready, so a failure above never leaves a wiped board.
    if [[ "$ERASE" == 1 ]]; then
        info "Erasing the board..."
        run "${ESPTOOL[@]}" --chip "$CHIP" -p "$PORT" -b "$BAUD" "$(esp_cmd erase-flash)"
    fi
    say
    info "Installing. Don't unplug the board..."
    run "${ESPTOOL[@]}" --chip "$CHIP" -p "$PORT" -b "$BAUD" "$(esp_cmd write-flash)" "${args[@]}"
    if [[ -n "$SECRET_DIR" ]]; then
        rm -rf "$SECRET_DIR"
        SECRET_DIR=""
    fi
    [[ "$DRY_RUN" == 1 ]] || ok "Installed $FW_LABEL."
}

# watch_for_ip: read the board's console (UART, 115200) for the address it
# gets after joining the pre-loaded network.
ADAPTER_IP=""
JOIN_FAILED=0
watch_for_ip() {
    local line end
    [[ "$DRY_RUN" == 1 || -z "$PORT" || "$WIFI_SET" != 1 ]] && return 0
    say
    info "Waiting for the adapter to join \"$WIFI_SSID\"..."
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
    say "     Power the board on and, within 5 minutes, join the Wi-Fi network"
    say "     HR-Adapter-Setup from your phone. A setup page opens by itself (or go"
    say "     to http://192.168.4.1). Pick your Wi-Fi and enter its password. It then"
    say "     shows the adapter's address."
}

next_steps() {
    say
    if [[ "$DRY_RUN" == 1 ]]; then
        ok "Dry run finished. Nothing was built, downloaded, erased or installed."
        return 0
    fi
    say "What to do next:"
    if [[ -n "$ADAPTER_IP" ]]; then
        ok "  1. Your adapter's address is  http://$ADAPTER_IP/  - bookmark it."
    elif [[ "$WIFI_SET" == 1 ]]; then
        if [[ "$JOIN_FAILED" == 1 ]]; then
            err "  1. The adapter couldn't join \"$WIFI_SSID\". Wrong password, or a 5 GHz network?"
        else
            say "  1. The adapter's address didn't show up in time."
        fi
        say "     Look for \"espressif\" in your router's list of devices, or set up"
        say "     Wi-Fi from your phone:"
        hotspot_steps
    else
        say "  1. Set up Wi-Fi:"
        hotspot_steps
    fi
    say "  2. In your router's settings, reserve that address for the adapter (often"
    say "     called DHCP or IP reservation), so it never changes."
    say "  3. Unplug the board and connect its other socket, labelled USB, to the"
    say "     freeze dryer. The dot at the top of the page turns green."
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) DRY_RUN=1; shift ;;
            --download) SOURCE=release; shift ;;
            --build) SOURCE=build; shift ;;
            --erase) ERASE=1; shift ;;
            --port)
                [[ -n "${2:-}" ]] || { usage; die "--port needs a value."; }
                PORT="$2"; shift 2 ;;
            --repo)
                [[ "${2:-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { usage; die "--repo needs OWNER/NAME."; }
                RELEASE_REPO="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) usage; die "unknown option: $1" ;;
        esac
    done

    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP

    say "${BLUE}==== Free Harvest installer ====${NC}"
    [[ "$DRY_RUN" == 1 ]] && info "Dry run: commands are shown, not run."

    disclaimer
    pick_port
    warn_native_port
    setup_tools
    detect_board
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
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
