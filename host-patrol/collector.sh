#!/usr/bin/env bash
set -euo pipefail

PORTS_CSV="${1:-}"

CPU_CORES="$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)"
if ! [[ "$CPU_CORES" =~ ^[0-9]+$ ]] || [[ "$CPU_CORES" -lt 1 ]]; then
  CPU_CORES=1
fi

if [[ -r /proc/loadavg ]]; then
  read -r LOAD_1M LOAD_5M LOAD_15M _ < /proc/loadavg
else
  LOAD_1M="0.00"
  LOAD_5M="0.00"
  LOAD_15M="0.00"
fi

if [[ -r /proc/meminfo ]]; then
  MEM_USED_PCT="$(awk '
    /^MemTotal:/ { total = $2 }
    /^MemAvailable:/ { avail = $2; has_avail = 1 }
    /^MemFree:/ { memfree = $2 }
    /^Buffers:/ { buffers = $2 }
    /^Cached:/ { cached = $2 }
    END {
      if (total <= 0) { print 0; exit }
      if (!has_avail) { avail = memfree + buffers + cached }
      used_pct = int(((total - avail) * 100) / total)
      if (used_pct < 0) used_pct = 0
      if (used_pct > 100) used_pct = 100
      print used_pct
    }
  ' /proc/meminfo)"
elif command -v free >/dev/null 2>&1; then
  MEM_USED_PCT="$(free -m | awk '/^Mem:/ && $2 > 0 { printf "%d\n", ($3 * 100) / $2; exit }')"
  MEM_USED_PCT="${MEM_USED_PCT:-0}"
else
  MEM_USED_PCT=0
fi

read -r DISK_MAX_PCT DISK_MAX_MOUNT <<< "$(
  (df -P -x tmpfs -x devtmpfs -x squashfs 2>/dev/null || df -P 2>/dev/null) | awk '
    BEGIN { max_pct = 0; max_mnt = "/" }
    NR > 1 && $1 !~ /^(tmpfs|devtmpfs|squashfs)$/ && $5 ~ /^[0-9]+%$/ {
      pct = $5 + 0
      if (pct >= max_pct) {
        max_pct = pct
        max_mnt = $6
        for (i = 7; i <= NF; i++) max_mnt = max_mnt " " $i
      }
    }
    END { printf "%d %s\n", max_pct, max_mnt }
  '
)"

read -r INODE_MAX_PCT INODE_MAX_MOUNT <<< "$(
  (df -Pi -x tmpfs -x devtmpfs -x squashfs 2>/dev/null || df -Pi 2>/dev/null) | awk '
    BEGIN { max_pct = 0; max_mnt = "/" }
    NR > 1 && $1 !~ /^(tmpfs|devtmpfs|squashfs)$/ && $5 ~ /^[0-9]+%$/ {
      pct = $5 + 0
      if (pct >= max_pct) {
        max_pct = pct
        max_mnt = $6
        for (i = 7; i <= NF; i++) max_mnt = max_mnt " " $i
      }
    }
    END { printf "%d %s\n", max_pct, max_mnt }
  '
)"

ZOMBIE_COUNT="$(ps -eo stat= 2>/dev/null | awk '$1 ~ /^Z/ { c++ } END { print c + 0 }')"
ZOMBIE_COUNT="${ZOMBIE_COUNT:-0}"

if command -v ss >/dev/null 2>&1; then
  read -r TCP_ESTABLISHED TCP_TIME_WAIT TCP_CLOSE_WAIT TCP_LISTEN <<< "$(
    ss -tan 2>/dev/null | awk '
      NR > 1 {
        if ($1 == "ESTAB" || $1 == "ESTABLISHED") estab++
        else if ($1 == "TIME-WAIT" || $1 == "TIME_WAIT") tw++
        else if ($1 == "CLOSE-WAIT" || $1 == "CLOSE_WAIT") cw++
        else if ($1 == "LISTEN") lst++
      }
      END { printf "%d %d %d %d\n", estab + 0, tw + 0, cw + 0, lst + 0 }
    '
  )"
else
  TCP_ESTABLISHED=0
  TCP_TIME_WAIT=0
  TCP_CLOSE_WAIT=0
  TCP_LISTEN=0
fi

PORTS_DOWN="none"
if [[ -n "$PORTS_CSV" && "$PORTS_CSV" != "-" ]]; then
  down_list=()
  listening_ports=""
  if command -v ss >/dev/null 2>&1; then
    listening_ports="$(ss -lnt 2>/dev/null | awk 'NR > 1 { print $4 }' || true)"
  fi
  IFS=',' read -r -a port_arr <<< "$PORTS_CSV"
  for raw_port in "${port_arr[@]}"; do
    port="${raw_port//[[:space:]]/}"
    [[ -z "$port" ]] && continue
    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
      continue
    fi
    is_up=0
    if [[ -n "$listening_ports" ]]; then
      if printf '%s\n' "$listening_ports" | grep -Eq "[:.]${port}$"; then
        is_up=1
      fi
    fi
    if [[ "$is_up" -eq 0 ]]; then
      if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
        exec 3>&-
        exec 3<&-
        is_up=1
      fi
    fi
    if [[ "$is_up" -eq 0 ]]; then
      down_list+=("$port")
    fi
  done
  if [[ "${#down_list[@]}" -gt 0 ]]; then
    PORTS_DOWN="$(IFS=','; echo "${down_list[*]}")"
  fi
fi

cat <<EOF
CPU_CORES=${CPU_CORES}
LOAD_1M=${LOAD_1M}
LOAD_5M=${LOAD_5M}
LOAD_15M=${LOAD_15M}
MEM_USED_PCT=${MEM_USED_PCT}
DISK_MAX_PCT=${DISK_MAX_PCT}
DISK_MAX_MOUNT=${DISK_MAX_MOUNT}
INODE_MAX_PCT=${INODE_MAX_PCT}
INODE_MAX_MOUNT=${INODE_MAX_MOUNT}
ZOMBIE_COUNT=${ZOMBIE_COUNT}
TCP_ESTABLISHED=${TCP_ESTABLISHED}
TCP_TIME_WAIT=${TCP_TIME_WAIT}
TCP_CLOSE_WAIT=${TCP_CLOSE_WAIT}
TCP_LISTEN=${TCP_LISTEN}
PORTS_DOWN=${PORTS_DOWN}
EOF
