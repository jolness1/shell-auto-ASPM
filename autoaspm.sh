#!/bin/bash
# Usage: sudo ./autoaspm.sh [--dry-run]

set -euo pipefail
# consts
readonly ASPM_DISABLED=0  # 0b00
readonly ASPM_L0S=1       # 0b01  
readonly ASPM_L1=2        # 0b10
readonly ASPM_L0S_L1=3    # 0b11
readonly PCI_ADDR_REGEX='^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F]$'

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    readonly RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' NC='\033[0m'
else
    readonly RED='' GREEN='' YELLOW='' NC=''
fi

# logging
log_info() { printf "%b[INFO]%b %s\n" "$GREEN" "$NC" "$*"; }
log_warn() { printf "%b[WARN]%b %s\n" "$YELLOW" "$NC" "$*" >&2; }
log_error() { printf "%b[ERROR]%b %s\n" "$RED" "$NC" "$*" >&2; }

# prerequisites check
check_prereqs() {
    local dry_run="${1:-false}"

    if [[ "$(uname -s)" != "Linux" ]]; then
        log_error "This script only runs on Linux-based systems"
        exit 1
    fi
    
    if [[ $EUID -ne 0 ]]; then
        log_error "This script needs root privileges to run"
        exit 1
    fi
    
    if ! command -v lspci &>/dev/null; then
        log_error "lspci not detected. Please install pciutils"
        exit 1
    fi
    
    if [[ "$dry_run" != "true" ]] && ! command -v setpci &>/dev/null; then
        log_error "setpci not detected. Please install pciutils"
        exit 1
    fi
}

# read all bytes from device
read_all_bytes() {
    local device="$1"
    local all_bytes line hex_part
    local lspci_output
    if ! lspci_output=$(lspci -D -s "$device" -xxx 2>/dev/null | sed '1d'); then
        log_error "Failed to read PCI config space for device $device"
        return 1
    fi

    all_bytes=""
    while IFS= read -r line; do
        if [[ "$line" == *": "* ]]; then
            hex_part="${line#*: }"
            hex_part="${hex_part// /}"
            all_bytes+="$hex_part"
        fi
    done <<< "$lspci_output"
    
    # check min length (256 bytes = 512 hex chars)
    if [[ ${#all_bytes} -lt 512 ]]; then
        log_error "Failed to read sufficient bytes from device $device (got ${#all_bytes} chars, need 512)"
        return 1
    fi
    
    echo "$all_bytes"
}

# convert hex string to decimal (pure bash, no subshell)
hex_to_dec() {
    echo $(( 16#$1 ))
}

get_config_byte() {
    local hex_bytes="$1"
    local pos="$2"
    local offset
    local byte_hex

    if [[ ! "$pos" =~ ^[0-9]+$ ]]; then
        return 1
    fi

    offset=$((pos * 2))

    if (( pos < 0 || offset + 2 > ${#hex_bytes} )); then
        return 1
    fi

    byte_hex="${hex_bytes:$offset:2}"
    if [[ ! "$byte_hex" =~ ^[[:xdigit:]]{2}$ ]]; then
        return 1
    fi

    hex_to_dec "$byte_hex"
}

# Walk the PCI capabilities linked list to find the PCIe capability (ID 0x10).
# Returns the offset of the ASPM control register (cap_start + 0x10).
find_byte_to_patch() {
    local hex_bytes="$1"
    local pos="$2"
    local max_caps=48  # PCI spec allows at most 48 capabilities
    local cap_id next_pos i

    pos=$(get_config_byte "$hex_bytes" "$pos") || {
        log_error "Invalid PCI capability pointer"
        return 1
    }

    for (( i = 0; i < max_caps; i++ )); do
        # A next-pointer of 0 means end of list
        if [[ $pos -eq 0 ]]; then
            return 1
        fi

        if (( pos < 64 || pos > 255 || pos + 16 > 255 )); then
            log_error "Invalid PCI capability offset 0x$(printf "%02x" "$pos")"
            return 1
        fi

        # Read the capability ID at this position
        cap_id=$(get_config_byte "$hex_bytes" "$pos") || {
            log_error "Could not read capability ID at 0x$(printf "%02x" "$pos")"
            return 1
        }

        if [[ $cap_id -eq 16 ]]; then  # 0x10 = PCI Express
            echo $((pos + 16))
            return 0
        fi

        next_pos=$(get_config_byte "$hex_bytes" $((pos + 1))) || {
            log_error "Could not read next capability pointer at 0x$(printf "%02x" $((pos + 1)))"
            return 1
        }

        if [[ $next_pos -eq $pos ]]; then
            log_error "PCI capability list loop detected at 0x$(printf "%02x" "$pos")"
            return 1
        fi

        pos="$next_pos"
    done

    log_error "PCIe capability not found after $max_caps iterations"
    return 1
}

# patch byte
patch_byte() {
    local device="$1"
    local position="$2" 
    local value="$3"
    
    local hex_pos hex_val
    hex_pos=$(printf "%x" "$position")
    hex_val=$(printf "%02x" "$value")
    
    if ! setpci -s "$device" "${hex_pos}.B=${hex_val}" 2>/dev/null; then
        log_error "setpci failed for device $device at offset 0x${hex_pos}"
        return 1
    fi
}

# patch device
patch_device() {
    local addr="$1" 
    local aspm_value="$2"
    local dry_run="${3:-false}"
    
    local hex_bytes patch_pos byte_dec current_aspm

    if (( aspm_value < ASPM_DISABLED || aspm_value > ASPM_L0S_L1 )); then
        log_error "$addr: Invalid ASPM value $aspm_value"
        return 1
    fi
    
    hex_bytes=$(read_all_bytes "$addr") || {
        log_error "Failed to read bytes from device $addr"
        return 1
    }
    
    patch_pos=$(find_byte_to_patch "$hex_bytes" 52) || {  # 0x34 = 52
        log_error "Failed to find patch position for device $addr"
        return 1
    }
    
    # get current byte value
    byte_dec=$(get_config_byte "$hex_bytes" "$patch_pos") || {
        log_error "Failed to read ASPM control byte for device $addr"
        return 1
    }
    current_aspm=$((byte_dec & 3))
    
    if [[ $current_aspm -ne $aspm_value ]]; then
        local patched_byte=$(( (byte_dec & 0xfc) | aspm_value ))
        
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY RUN] Would enable ASPM $(get_aspm_name "$aspm_value") for: $addr (current=$(get_aspm_name "$current_aspm"))"
        else
            patch_byte "$addr" "$patch_pos" "$patched_byte" || return 1
            # Verify the write actually persisted; setpci can return 0 even when the
            # kernel/driver silently rejects the write (e.g. NVIDIA owns the register).
            local verify_bytes verify_byte verify_aspm
            verify_bytes=$(read_all_bytes "$addr") || {
                log_warn "$addr: Write sent but could not verify (re-read failed)"
                return 0
            }
            verify_byte=$(get_config_byte "$verify_bytes" "$patch_pos") || {
                log_warn "$addr: Write sent but could not verify (ASPM control byte unreadable)"
                return 0
            }
            verify_aspm=$(( verify_byte & 3 ))
            if [[ $verify_aspm -ne $aspm_value ]]; then
                log_warn "$addr: Write rejected by kernel/driver — ASPM remains $(get_aspm_name "$verify_aspm") (the device driver may be managing ASPM for this device)"
            else
                log_info "$addr: Enabled ASPM $(get_aspm_name "$aspm_value")"
            fi
        fi
    else
        if [[ "$dry_run" == "true" ]]; then
            log_info "[DRY RUN] Already has ASPM $(get_aspm_name "$aspm_value") enabled for: $addr"
        else
            log_info "$addr: Already has ASPM $(get_aspm_name "$aspm_value") enabled"
        fi
    fi
}

# ASPM name conversion
get_aspm_name() {
    case $1 in
        "$ASPM_DISABLED") echo "DISABLED" ;;
        "$ASPM_L0S") echo "L0s" ;;
        "$ASPM_L1") echo "L1" ;;
        "$ASPM_L0S_L1") echo "L0sL1" ;;
        *) echo "UNKNOWN($1)" ;;
    esac
}

# parse ASPM mode from string to numeric
parse_aspm_mode() {
    local mode="$1"
    mode="${mode//[[:space:]]/}"
    
    case "$mode" in
        "L0s") echo $ASPM_L0S ;;
        "L1") echo $ASPM_L1 ;;
        "L0sL1"|"L1L0s") echo $ASPM_L0S_L1 ;;
        *) return 1 ;;
    esac
}

validate_pci_addr() {
    [[ "$1" =~ $PCI_ADDR_REGEX ]]
}

# split a comma-separated address list and append validated entries to the named array
parse_addr_csv() {
    local csv="$1"
    local -n out_array="$2"
    local addr addrs=()

    IFS=',' read -ra addrs <<< "$csv"
    for addr in "${addrs[@]}"; do
        addr="${addr//[[:space:]]/}"
        [[ -z "$addr" ]] && continue
        if ! validate_pci_addr "$addr"; then
            log_error "Invalid PCI address '$addr' (expected format DDDD:BB:DD.F, e.g. 0000:00:1b.0)"
            exit 1
        fi
        if ! addr_in_list "$addr" out_array; then
            out_array+=("$addr")
        fi
    done
}

# check whether addr is present in the named array
addr_in_list() {
    local addr="$1"
    local -n list_ref="$2"
    local item

    for item in "${list_ref[@]}"; do
        [[ "$item" == "$addr" ]] && return 0
    done
    return 1
}

# list supported devices
list_supported_devices() {
    local lspci_output
    
    # full lspci output
    if ! lspci_output=$(lspci -D -vv 2>/dev/null); then
        log_error "Failed to list PCI devices with lspci"
        return 1
    fi
    printf "%s\n" "$lspci_output" | awk '
    BEGIN { 
        device = ""
        device_block = ""
    }
    
    # Match device address line
    /^([0-9a-fA-F]{4}:)?[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F]/ {
        # Process previous device block if we have one
        if (device != "" && device_block != "") {
            process_device(device, device_block)
        }
        
        # Start new device
        device = $1 
        device_block = $0
        next
    }
    
    # Accumulate lines for current device
    device != "" {
        device_block = device_block "\n" $0
    }
    
    # Process final device at end
    END {
        if (device != "" && device_block != "") {
            process_device(device, device_block)
        }
    }
    
    function process_device(dev_addr, block_text, lines, count, i, line, header, aspm_text) {
        count = split(block_text, lines, "\n")
        header = lines[1]
        sub(/^[^ ]+ +/, "", header)

        for (i = 1; i <= count; i++) {
            line = lines[i]
            # LnkCap reports hardware support. LnkCtl reports current state, and
            # L1 PM Substates use separate controls that this script does not edit.
            if (line !~ /^[[:space:]]*LnkCap:/) {
                continue
            }

            if (line ~ /ASPM not supported/) {
                return
            }

            if (match(line, /ASPM [^,]*/)) {
                aspm_text = substr(line, RSTART+5, RLENGTH-5)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", aspm_text)
                print dev_addr "|" aspm_text "|" header
            }
            return
        }
    }'
}

show_help() {
    cat << 'EOF'
Usage: sudo ./autoaspm.sh [OPTIONS]

Enable PCIe ASPM on supported devices to reduce power consumption.

OPTIONS:
  -h, --help                Show this help
  -n, --dry-run             Preview changes without applying
  -c, --config FILE         Path to config file (default: /etc/autoaspm.conf)
  --l1-only ADDR[,ADDR...]  Only enable L1 (never L0s) for these PCI addresses
  --exclude ADDR[,ADDR...]  Skip these PCI addresses entirely

Examples:
    sudo ./autoaspm.sh --dry-run     # Safe preview
    sudo ./autoaspm.sh               # Apply ASPM settings
    sudo ./autoaspm.sh -c /etc/autoaspm.conf
    sudo ./autoaspm.sh --l1-only 0000:00:1b.0
    sudo ./autoaspm.sh --exclude 0000:00:1b.0,0000:00:1c.0
EOF
}

main() {
    local config_file="/etc/autoaspm.conf"
    local config_file_explicit=false
    local pass_args=("$@")
    local i

    # Pre-pass to find -c/--config flag if specified
    for (( i=0; i<${#pass_args[@]}; i++ )); do
        case "${pass_args[i]}" in
            -c|--config)
                if (( i + 1 < ${#pass_args[@]} )); then
                    config_file="${pass_args[i+1]}"
                    config_file_explicit=true
                else
                    log_error "-c/--config requires a file argument"
                    exit 1
                fi
                ;;
        esac
    done

    if [[ "$config_file_explicit" == "true" ]]; then
        if [[ ! -f "$config_file" ]]; then
            log_error "Config file '$config_file' not found"
            exit 1
        fi
        source "$config_file"
    elif [[ -f "$config_file" ]]; then
        source "$config_file"
    fi

    local dry_run=false
    if [[ "${DRY_RUN:-}" == "true" || "${DRY_RUN:-}" == "1" ]]; then
        dry_run=true
    fi

    local failures=0
    local devices_output
    local devices=()
    local l1_only_addrs=()
    local excluded_addrs=()

    if [[ -n "${L1_ONLY:-}" ]]; then
        parse_addr_csv "$L1_ONLY" l1_only_addrs
    fi

    if [[ -n "${EXCLUDE:-}" ]]; then
        parse_addr_csv "$EXCLUDE" excluded_addrs
    fi

    local args=()
    if [[ -n "${OPTIONS:-}" ]]; then
        eval "args+=(${OPTIONS})"
    fi
    args+=("$@")

    set -- "${args[@]}"

    # parse args
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h|--help) show_help; exit 0 ;;
            -n|--dry-run) dry_run=true; shift ;;
            -c|--config)
                [[ $# -ge 2 ]] || { log_error "-c/--config requires an argument"; exit 1; }
                shift 2
                ;;
            --l1-only)
                [[ $# -ge 2 ]] || { log_error "--l1-only requires an argument"; exit 1; }
                parse_addr_csv "$2" l1_only_addrs
                shift 2
                ;;
            --exclude)
                [[ $# -ge 2 ]] || { log_error "--exclude requires an argument"; exit 1; }
                parse_addr_csv "$2" excluded_addrs
                shift 2
                ;;
            *) log_error "Unknown option: $1"; show_help; exit 1 ;;
        esac
    done
    
    check_prereqs "$dry_run"

    # exclude takes precedence over l1-only when a device is listed in both
    local addr
    for addr in "${l1_only_addrs[@]}"; do
        if addr_in_list "$addr" excluded_addrs; then
            log_warn "$addr: listed in both --l1-only and --exclude; exclude takes precedence"
        fi
    done
    
    # get supported devices
    devices_output=$(list_supported_devices) || exit 1
    if [[ -n "$devices_output" ]]; then
        mapfile -t devices <<< "$devices_output"
    else
        devices=()
    fi
    
    if [[ ${#devices[@]} -eq 0 ]]; then
        log_warn "No ASPM-capable devices found"
        exit 0
    fi
    
    log_info "Found ${#devices[@]} ASPM-capable device(s)"
    
    # process each device
    for device_info in "${devices[@]}"; do
        if [[ -z "$device_info" ]]; then
            continue
        fi
        
        IFS='|' read -r device_addr aspm_mode_text device_desc <<< "$device_info"
        
        if [[ -z "$device_addr" || -z "$aspm_mode_text" ]]; then
            log_warn "Skipping malformed device info: '$device_info'"
            continue
        fi

        if addr_in_list "$device_addr" excluded_addrs; then
            log_info "$device_addr: Skipping (excluded via --exclude)"
            continue
        fi
        
        local aspm_numeric
        if ! aspm_numeric=$(parse_aspm_mode "$aspm_mode_text"); then
            log_warn "Skipping $device_addr: unknown ASPM support mode '$aspm_mode_text'"
            continue
        fi

        if addr_in_list "$device_addr" l1_only_addrs; then
            if (( aspm_numeric & ASPM_L1 )); then
                aspm_numeric=$ASPM_L1
            else
                log_warn "$device_addr: --l1-only requested but device does not support L1; skipping"
                continue
            fi
        fi
        
        log_info "Processing $device_addr ($aspm_mode_text) - ${device_desc:-Unknown device}"
        if ! patch_device "$device_addr" "$aspm_numeric" "$dry_run"; then
            log_warn "$device_addr: Skipping after error"
            ((failures += 1))
        fi
    done

    if (( failures > 0 )); then
        log_warn "ASPM configuration completed with $failures device error(s)"
        exit 1
    fi
    
    if [[ "$dry_run" == "false" ]]; then
        log_info "ASPM configuration completed successfully"
    fi
}

# only run main if script is executed directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
