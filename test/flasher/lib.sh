#!/usr/bin/env bash
# Helpers shared by the flasher tests and their stubs: fake ESP images and
# partition tables, made with printf so no ESP-IDF is needed.

# le32 VALUE: four little-endian bytes.
le32() {
    local v=$(($1)) i
    for i in 0 8 16 24; do
        # shellcheck disable=SC2059
        printf "\\$(printf '%03o' $(((v >> i) & 255)))"
    done
}

# make_pt CSV OUT: compile a partition CSV into the binary table format.
make_pt() {
    local csv="$1" out="$2" name type sub off size t s
    : >"$out"
    while IFS=, read -r name type sub off size _; do
        name="${name//[[:space:]]/}"
        [[ -z "$name" || "$name" == \#* ]] && continue
        type="${type//[[:space:]]/}"; sub="${sub//[[:space:]]/}"
        off="${off//[[:space:]]/}"; size="${size//[[:space:]]/}"
        case "$type" in app) t=0 ;; data) t=1 ;; *) t=255 ;; esac
        case "$sub" in
            ota_0) s=16 ;; ota_1) s=17 ;; nvs) s=2 ;; ota) s=0 ;; phy) s=1 ;; spiffs) s=130 ;; *) s=0 ;;
        esac
        {
            printf '\252\120'
            # shellcheck disable=SC2059
            printf "\\$(printf '%03o' "$t")\\$(printf '%03o' "$s")"
            le32 "$off"
            le32 "$size"
            printf '%-16s' "$name" | tr ' ' '\0'
            le32 0
        } >>"$out"
    done <"$csv"
    while [[ $(wc -c <"$out") -lt 3072 ]]; do printf '\377' >>"$out"; done
}

# make_image OUT CHIP_ID: a minimal ESP image header (magic E9, chip id at 12).
make_image() {
    local out="$1" id="$2"
    {
        printf '\351\003\002\040'
        le32 0x40370000
        printf '\356\000\000\000'
        # shellcheck disable=SC2059
        printf "\\$(printf '%03o' "$id")\\000"
        printf '\000\000\000\000\000\000\000\000\000\000'
        printf 'fake image body'
    } >"$out"
}
