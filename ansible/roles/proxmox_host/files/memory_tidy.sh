#!/bin/bash
# =============================================================================
# memory-tidy: weekly, gentle memory clean-up on a Proxmox host.
# Managed by Ansible (Roles/proxmox_host, tag memory_tidy). Run by
# memory-tidy.timer at a quiet hour (Sunday 16:30 Berlin, 2026-11-24).
#
# Why: pve-01 swapped 10 GB of VM memory out on 2026-11-22 while its free memory
# ROSE (7.8 -> 18 GB): memory was so fragmented (no free 4 MB blocks, 94% of
# compactions failing) that the kernel kept reclaiming to build large blocks.
# Swapped-out pages stay out until touched, so swap only ever fills up.
# docs/incidents/2026-11-21-host-stalls-pve-03-pve-02.md.
#
# What it does, only when the host is calm (memory PSI low, no vzdump):
#   1. drop clean page cache (never dirty data, never the ZFS ARC)
#   2. compact memory, so large free blocks exist again
#   3. bring swap back into RAM, one swap device at a time, smallest first,
#      only when that device's used swap fits in MemAvailable with headroom
#      to spare; otherwise skip it and say so
#   4. compact again
# Writes node_exporter textfile metrics (memory_tidy_*) for Grafana.
#
# Usage: memory-tidy [--dry-run]     (--dry-run: measure and report only)
# =============================================================================
set -euo pipefail

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1
HEADROOM_KB="${MEMORY_TIDY_HEADROOM_KB:-4194304}"   # 4 GiB left over after a swap-in
PSI_MAX="${MEMORY_TIDY_PSI_MAX:-5}"                 # memory PSI "some" avg60, percent
PROM_DIR="${MEMORY_TIDY_PROM_DIR:-/var/lib/prometheus/node-exporter}"

log() { echo "memory-tidy: $*"; }
meminfo_kb() { awk -v k="$1:" '$1==k {print $2}' /proc/meminfo; }
psi_some60() { awk '/^some/ {split($3,a,"="); print a[2]}' /proc/pressure/memory; }
# Free blocks of 2 MB and 4 MB (orders 9 and 10) in zone Normal: what THP and
# compaction need, and what was missing on pve-01.
big_blocks() { awk '$4=="Normal" {print $14+$15}' /proc/buddyinfo; }
swap_used_kb() { echo $(( $(meminfo_kb SwapTotal) - $(meminfo_kb SwapFree) )); }
calm() { awk -v p="$(psi_some60)" -v m="$PSI_MAX" 'BEGIN {exit !(p < m)}'; }
backup_running() { pgrep -x vzdump >/dev/null || pgrep -f 'task UPID:.*:vzdump:' >/dev/null; }

skip_reason=""
swap_before=$(swap_used_kb); blocks_before=$(big_blocks)
devices_done=0; devices_skipped=0

if backup_running; then
  skip_reason="backup_running"
elif ! calm; then
  skip_reason="memory_pressure"
fi

if [ -n "$skip_reason" ]; then
  log "skipped: $skip_reason (PSI some avg60 $(psi_some60)%)"
else
  log "before: swap used $((swap_before/1024)) MB, MemAvailable $(( $(meminfo_kb MemAvailable)/1024 )) MB, free 2-4 MB blocks $blocks_before, PSI $(psi_some60)%"
  if [ $DRY -eq 0 ]; then
    sync
    echo 1 > /proc/sys/vm/drop_caches          # clean page cache only
    echo 1 > /proc/sys/vm/compact_memory
  fi
  log "after cache drop + compaction: free 2-4 MB blocks $(big_blocks)"

  # Swap devices, smallest used first: <used_kb> <device> <priority>
  while read -r used dev prio; do
    [ "$used" -eq 0 ] && continue
    avail=$(meminfo_kb MemAvailable)
    need=$(( used + HEADROOM_KB + $(cat /proc/sys/vm/min_free_kbytes) ))
    if [ "$need" -ge "$avail" ]; then
      log "keep $dev in swap: $((used/1024)) MB used, needs $((need/1024)) MB, only $((avail/1024)) MB available"
      devices_skipped=$((devices_skipped+1)); continue
    fi
    if ! calm || backup_running; then
      log "stop before $dev: host no longer calm"; devices_skipped=$((devices_skipped+1)); break
    fi
    log "swap-in $dev: $((used/1024)) MB back to RAM ($((avail/1024)) MB available)"
    if [ $DRY -eq 0 ]; then
      swapoff "$dev"
      if [ "$prio" -ge 0 ]; then swapon -p "$prio" "$dev"; else swapon "$dev"; fi
    fi
    devices_done=$((devices_done+1))
  done < <(awk 'NR>1 {print $4, $1, $5}' /proc/swaps | sort -n)

  [ $DRY -eq 0 ] && echo 1 > /proc/sys/vm/compact_memory
  log "after: swap used $(( $(swap_used_kb)/1024 )) MB, free 2-4 MB blocks $(big_blocks), devices swapped in $devices_done, kept $devices_skipped"
fi

[ $DRY -eq 1 ] && { log "dry run: nothing changed, no metrics written"; exit 0; }

if [ -d "$PROM_DIR" ]; then
  tmp=$(mktemp "$PROM_DIR/.memory_tidy.XXXXXX")
  cat > "$tmp" <<EOF
# HELP memory_tidy_last_run_timestamp_seconds Last run of memory-tidy.
# TYPE memory_tidy_last_run_timestamp_seconds gauge
memory_tidy_last_run_timestamp_seconds $(date +%s)
# HELP memory_tidy_skipped 1 if the last run did nothing (reason label).
# TYPE memory_tidy_skipped gauge
memory_tidy_skipped{reason="${skip_reason:-none}"} $([ -n "$skip_reason" ] && echo 1 || echo 0)
# HELP memory_tidy_swap_used_bytes Swap used before and after the last run.
# TYPE memory_tidy_swap_used_bytes gauge
memory_tidy_swap_used_bytes{phase="before"} $((swap_before*1024))
memory_tidy_swap_used_bytes{phase="after"} $(( $(swap_used_kb)*1024 ))
# HELP memory_tidy_free_big_blocks Free 2 MB + 4 MB blocks in zone Normal, before and after.
# TYPE memory_tidy_free_big_blocks gauge
memory_tidy_free_big_blocks{phase="before"} $blocks_before
memory_tidy_free_big_blocks{phase="after"} $(big_blocks)
# HELP memory_tidy_swap_devices Swap devices brought back into RAM, or kept, in the last run.
# TYPE memory_tidy_swap_devices gauge
memory_tidy_swap_devices{result="swapped_in"} $devices_done
memory_tidy_swap_devices{result="kept"} $devices_skipped
EOF
  chmod 0644 "$tmp"; mv "$tmp" "$PROM_DIR/memory_tidy.prom"
fi
