#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  sudo ./pcie_retrain_timing.sh --list
  sudo ./pcie_retrain_timing.sh <BDF> [--retrain] [--timeout-ms N] [--interval-ms N]

Options:
  --list           Discover PCIe Root Port BDFs (Device/Port Type == 4) and Root Bus mappings
  <BDF>            Target device Bus:Device.Function, e.g., 0007:00:01.0
  --retrain        Trigger Link Retrain (set Link Control bit 5) and measure LinkTraining 0 -> 1 -> 0 timing
  --timeout-ms N   Timeout in milliseconds waiting to return to L0 after retrain (default: 2000)
  --interval-ms N  Polling interval in milliseconds (default: 0 for tight loop; e.g., 1, 2, 5)

Notes:
  - Writing PCI config space to trigger retrain requires root privileges.
  - Retraining is typically performed on a Root Port or Switch Downstream Port BDF rather than an Endpoint.
EOF
  exit 1
}

# Find the PCIe Capability (Cap ID = 0x10) offset via setpci (for a given BDF)
find_pcie_cap_offset_setpci() {
  local bdf="$1"
  local status
  status=$(( 16#$(setpci -s "$bdf" 06.w) ))
  if (( (status & 0x10) == 0 )); then
    return 1
  fi

  local ptr=$(( 16#$(setpci -s "$bdf" 34.b) & 0xFC ))
  local visited=0
  while (( ptr != 0 && visited < 48 )); do
    local cap_hdr cap_id next_ptr
    cap_hdr=$(setpci -s "$bdf" "$(printf '%02x.w' "$ptr")")
    cap_id=$(( 16#${cap_hdr} & 0xFF ))
    next_ptr=$(( (16#${cap_hdr} >> 8) & 0xFC ))

    if (( cap_id == 0x10 )); then
      printf '0x%x\n' "$ptr"
      return 0
    fi
    ptr=$next_ptr
    visited=$(( visited + 1 ))
  done
  return 1
}

# Find the PCIe Capability (Cap ID = 0x10) byte offset from sysfs config binary
find_pcie_cap_offset_sysfs() {
  local dev_dir="$1"
  local cfg="${dev_dir}/config"
  [[ -r "$cfg" ]] || return 1

  # Check Status register (offset 0x06) bit 4 (Capabilities List)
  local status
  status=$(od -An -tx2 -j 6 -N 2 "$cfg" 2>/dev/null | tr -d ' ')
  [[ -n "$status" ]] || return 1
  if (( (16#${status} & 0x10) == 0 )); then
    return 1
  fi

  # Read Capabilities Pointer (offset 0x34)
  local ptr_hex ptr
  ptr_hex=$(od -An -tx1 -j 52 -N 1 "$cfg" 2>/dev/null | tr -d ' ')
  [[ -n "$ptr_hex" ]] || return 1
  ptr=$(( 16#${ptr_hex} & 0xFC ))

  local visited=0
  while (( ptr != 0 && visited < 48 )); do
    local cap_word cap_id next_ptr
    cap_word=$(od -An -tx2 -j "$ptr" -N 2 "$cfg" 2>/dev/null | tr -d ' ')
    [[ -n "$cap_word" ]] || return 1
    cap_id=$(( 16#${cap_word} & 0xFF ))
    next_ptr=$(( (16#${cap_word} >> 8) & 0xFC ))

    if (( cap_id == 0x10 )); then
      printf '%d\n' "$ptr"
      return 0
    fi
    ptr=$next_ptr
    visited=$(( visited + 1 ))
  done
  return 1
}

# Read Device/Port Type from PCI Express Capabilities Register (cap_off + 0x02), bits [7:4]
get_pcie_port_type() {
  local dev_dir="$1"
  local cap_off="$2"
  local cfg="${dev_dir}/config"
  local pcie_cap_off=$(( cap_off + 2 ))
  local pcie_cap
  pcie_cap=$(od -An -tx2 -j "$pcie_cap_off" -N 2 "$cfg" 2>/dev/null | tr -d ' ')
  [[ -n "$pcie_cap" ]] || return 1
  # Device/Port Type == 4 indicates "Root Port of PCI Express Root Complex"
  printf '%d\n' "$(( (16#${pcie_cap} >> 4) & 0x0F ))"
}

# List PCIe Root Port BDFs and Root Bus / Host Bridge mappings
list_pcie_rc() {
  echo "=== 1. PCIe Root Port BDFs (RC Downstream Ports) ==="
  local found_any=0

  for dev_dir in /sys/bus/pci/devices/*; do
    [[ -d "$dev_dir" ]] || continue
    local bdf
    bdf=$(basename "$dev_dir")

    local cap_off
    cap_off=$(find_pcie_cap_offset_sysfs "$dev_dir" || true)
    [[ -n "$cap_off" ]] || continue

    local port_type
    port_type=$(get_pcie_port_type "$dev_dir" "$cap_off" || true)
    if [[ "$port_type" == "4" ]]; then
      found_any=1
      local drv="none"
      if [[ -L "${dev_dir}/driver" ]]; then
        drv=$(basename "$(readlink -f "${dev_dir}/driver")")
      fi

      local sub_bus="N/A"
      if [[ -r "${dev_dir}/subordinate_bus_number" ]]; then
        sub_bus=$(cat "${dev_dir}/subordinate_bus_number")
      fi

      local sec_bus="N/A"
      if [[ -r "${dev_dir}/secondary_bus_number" ]]; then
        sec_bus=$(cat "${dev_dir}/secondary_bus_number")
      fi

      local desc=""
      if command -v lspci >/dev/null 2>&1; then
        desc=$(lspci -s "$bdf" 2>/dev/null | sed "s/^${bdf}[[:space:]]*//")
      fi

      printf "BDF=%s | driver=%-10s | sec_bus=0x%s sub_bus=0x%s | %s\n" \
        "$bdf" "$drv" "$sec_bus" "$sub_bus" "$desc"
    fi
  done

  if (( found_any == 0 )); then
    echo "No PCIe Root Ports (Device/Port Type == 4) found in PCI config space."
  fi

  echo ""
  echo "=== 2. PCIe Root Bus / Host Bridge Mappings ==="
  local found_bus=0
  for bus_dir in /sys/devices/pci* /sys/devices/*/*/pci*; do
    [[ -d "$bus_dir" ]] || continue
    local base
    base=$(basename "$bus_dir")
    # Match root bus names like pci0000:00 or pci0007:00 (exclude child PCI devices like 0007:00:01.0)
    if [[ "$base" =~ ^pci[0-9a-fA-F]{4}:[0-9a-fA-F]{2}$ ]]; then
      found_bus=1
      local real_path parent_dev
      real_path=$(readlink -f "$bus_dir")
      parent_dev=$(basename "$(dirname "$real_path")")
      echo "RootBus=${base} | parent_node=${parent_dev} | sysfs=${real_path}"
    fi
  done

  if (( found_bus == 0 )); then
    echo "No PCIe Root Bus directories found under /sys/devices."
  fi

}

BDF=""
DO_LIST=0
DO_RETRAIN=0
TIMEOUT_MS=2000
INTERVAL_MS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)
      DO_LIST=1
      shift
      ;;
    --retrain|--retain)
      # Accept --retain as an alias for --retrain
      DO_RETRAIN=1
      shift
      ;;
    --timeout-ms)
      [[ $# -ge 2 ]] || usage
      TIMEOUT_MS="$2"
      shift 2
      ;;
    --interval-ms)
      [[ $# -ge 2 ]] || usage
      INTERVAL_MS="$2"
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    -*)
      echo "Error: Unknown option '$1'" >&2
      usage
      ;;
    *)
      if [[ -z "$BDF" ]]; then
        BDF="$1"
      else
        echo "Error: Unexpected argument '$1'" >&2
        usage
      fi
      shift
      ;;
  esac
done

if (( DO_LIST == 1 )); then
  list_pcie_rc
  exit 0
fi

[[ -n "$BDF" ]] || usage

if ! command -v setpci >/dev/null 2>&1; then
  echo "Error: 'setpci' not found; please install pciutils" >&2
  exit 2
fi

# Normalize BDF by prepending default domain 0000: if omitted
if [[ "$BDF" =~ ^[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]]; then
  NORM_BDF="0000:${BDF}"
elif [[ "$BDF" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]]; then
  NORM_BDF="$BDF"
else
  echo "Error: Invalid BDF format '$BDF' (expected e.g. 0007:00:01.0)" >&2
  exit 2
fi

SYS_DEV="/sys/bus/pci/devices/${NORM_BDF}"
if [[ ! -d "$SYS_DEV" ]]; then
  echo "Error: Device ${NORM_BDF} does not exist in sysfs" >&2
  exit 2
fi

now_us() {
  date +%s%6N
}

decode_speed() {
  case "$1" in
    1) echo "Gen1 (2.5 GT/s)" ;;
    2) echo "Gen2 (5.0 GT/s)" ;;
    3) echo "Gen3 (8.0 GT/s)" ;;
    4) echo "Gen4 (16.0 GT/s)" ;;
    5) echo "Gen5 (32.0 GT/s)" ;;
    6) echo "Gen6 (64.0 GT/s)" ;;
    *) echo "Unknown (0x$(printf '%x' "$1"))" ;;
  esac
}

decode_width() {
  case "$1" in
    0)  echo "Down/Inactive (x0)" ;;
    1)  echo "x1" ;;
    2)  echo "x2" ;;
    4)  echo "x4" ;;
    8)  echo "x8" ;;
    12) echo "x12" ;;
    16) echo "x16" ;;
    32) echo "x32" ;;
    *)  echo "Unknown (code=$1)" ;;
  esac
}

# Sample LnkCtl (cap+0x10) and LnkSta (cap+0x12) fields:
# outputs: lnkctl lnksta speed_code width_code link_training dll_active
sample_link_regs() {
  local cap_hex="$1"
  local cap=$(( cap_hex ))
  local lnkctl_off=$(( cap + 0x10 ))
  local lnksta_off=$(( cap + 0x12 ))

  local lnkctl lnksta
  lnkctl=$(( 16#$(setpci -s "$NORM_BDF" "$(printf '%x.w' "$lnkctl_off")") ))
  lnksta=$(( 16#$(setpci -s "$NORM_BDF" "$(printf '%x.w' "$lnksta_off")") ))

  local speed_code=$(( lnksta & 0x0F ))
  local width_code=$(( (lnksta >> 4) & 0x3F ))
  local link_training=$(( (lnksta >> 11) & 0x01 ))
  local dll_active=$(( (lnksta >> 13) & 0x01 ))

  printf '%d %d %d %d %d %d\n' \
    "$lnkctl" "$lnksta" "$speed_code" "$width_code" "$link_training" "$dll_active"
}

print_link_summary() {
  local lnkctl="$1" lnksta="$2" speed_code="$3" width_code="$4" link_training="$5" dll_active="$6"
  local speed_str width_str l0_state
  speed_str=$(decode_speed "$speed_code")
  width_str=$(decode_width "$width_code")

  # Treat non-zero link width with LinkTraining == 0 as back in L0
  l0_state="NO"
  if (( width_code > 0 && link_training == 0 )); then
    l0_state="YES"
  fi

  printf 'LnkCtl=0x%04x LnkSta=0x%04x | Speed=%s | Width=%s | LinkTraining=%d | DLLActive=%d | L0=%s\n' \
    "$lnkctl" "$lnksta" "$speed_str" "$width_str" "$link_training" "$dll_active" "$l0_state"
}

CAP_HEX=$(find_pcie_cap_offset_setpci "$NORM_BDF" || true)
if [[ -z "$CAP_HEX" ]]; then
  echo "Error: PCIe Capability (0x10) not found for device ${NORM_BDF}" >&2
  exit 2
fi

read -r cur_ctl cur_sta cur_spd cur_wid cur_lt cur_dll < <(sample_link_regs "$CAP_HEX")
echo "Device: ${NORM_BDF} | PCIe Cap Base: ${CAP_HEX}"
echo -n "[Current State] "
print_link_summary "$cur_ctl" "$cur_sta" "$cur_spd" "$cur_wid" "$cur_lt" "$cur_dll"

if (( DO_RETRAIN == 0 )); then
  exit 0
fi

if [[ $EUID -ne 0 ]]; then
  echo "Error: --retrain requires root privileges; please run with sudo" >&2
  exit 2
fi

CAP=$(( CAP_HEX ))
LNKCTL_OFF=$(( CAP + 0x10 ))
LNKCTL_HEX=$(printf '%x.w' "$LNKCTL_OFF")

# Set Retrain Link (Link Control bit 5 = 0x0020) and start polling immediately
new_lnkctl=$(( cur_ctl | 0x0020 ))
trig_us=$(now_us)
deadline_us=$(( trig_us + TIMEOUT_MS * 1000 ))

echo "[Trigger Retrain] Writing LnkCtl bit 5 (0x$(printf '%04x' "$new_lnkctl")) @ ${trig_us} us (no pre-poll sleep)..."
setpci -s "$NORM_BDF" "$LNKCTL_HEX=$(printf '%04x' "$new_lnkctl")"

sleep_sec=""
if (( INTERVAL_MS > 0 )); then
  sleep_sec=$(awk "BEGIN { printf \"%.6f\", ${INTERVAL_MS} / 1000.0 }")
fi

saw_lt1=0
lt1_us=0
lt0_us=0
recovered=0
samples=0
final_vals=""

while true; do
  now=$(now_us)
  read -r s_ctl s_sta s_spd s_wid s_lt s_dll < <(sample_link_regs "$CAP_HEX")
  samples=$(( samples + 1 ))
  final_vals="$s_ctl $s_sta $s_spd $s_wid $s_lt $s_dll"

  # Record the first sample where LinkTraining transitions to 1
  if (( saw_lt1 == 0 && s_lt == 1 )); then
    saw_lt1=1
    lt1_us=$now
  fi

  # Once LinkTraining=1 was observed, record return to L0 when LinkTraining clears and width > 0
  if (( saw_lt1 == 1 && s_lt == 0 && s_wid > 0 )); then
    lt0_us=$now
    recovered=1
    break
  fi

  # Fallback if retrain finished faster than a single setpci read without catching LinkTraining=1
  if (( saw_lt1 == 0 && samples >= 2 && s_lt == 0 && s_wid > 0 )); then
    lt0_us=$now
    recovered=1
    break
  fi

  if (( now >= deadline_us )); then
    break
  fi

  if [[ -n "$sleep_sec" ]]; then
    sleep "$sleep_sec"
  fi
done

echo -n "[Post-Retrain State] "
# shellcheck disable=SC2086
print_link_summary $final_vals

echo "Samples: ${samples}"
if (( saw_lt1 == 1 )); then
  to_lt1_us=$(( lt1_us - trig_us ))
  awk "BEGIN { printf \"LinkTraining 0 -> 1 latency: %d us (%.3f ms)\\n\", ${to_lt1_us}, ${to_lt1_us} / 1000.0 }"
  if (( recovered == 1 )); then
    lt_dur_us=$(( lt0_us - lt1_us ))
    total_us=$(( lt0_us - trig_us ))
    awk "BEGIN { printf \"LinkTraining 1 -> 0 duration: %d us (%.3f ms)\\n\", ${lt_dur_us}, ${lt_dur_us} / 1000.0 }"
    awk "BEGIN { printf \"Total time (write -> back to L0): %d us (%.3f ms)\\n\", ${total_us}, ${total_us} / 1000.0 }"
  fi
else
  echo "LinkTraining 0 -> 1: Not separately observed (retrain may have completed within setpci read overhead)"
  if (( recovered == 1 )); then
    total_us=$(( lt0_us - trig_us ))
    awk "BEGIN { printf \"Total time (write -> back to L0): %d us (%.3f ms)\\n\", ${total_us}, ${total_us} / 1000.0 }"
  fi
fi

if (( recovered == 1 )); then
  echo "Result: Returned to L0"
  exit 0
else
  echo "Result: Timed out after ${TIMEOUT_MS} ms without returning to L0 (LinkTraining=${s_lt}, Width=${s_wid})"
  exit 1
fi
