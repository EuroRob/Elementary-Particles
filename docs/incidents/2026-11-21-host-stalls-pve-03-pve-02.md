# 2026-11-21: VMs freeze during the nightly backups on pve-03 (and pve-02)

Found while rolling out the kernel smoke test: VMs logged "soft lockup" and
"RCU stall" messages, meaning their virtual CPUs were not run for 20 to 80
seconds at a time. Read-only investigation; nothing changed on the hosts yet.

## pve-01: fixed on 2026-11-06, confirmed

The four pve-01 VMs whose kernel logs survive reboots (dns-01, comms-01,
dmz-nc-01, dmz-pg-01) logged **280 stall events between 2026-10-20 and
2026-11-06, and none since 2026-11-07**, the morning after the memory-headroom
fix (`vm.watermark_scale_factor` 125, `vm.min_free_kbytes` 1 GB, THP defrag
`defer+madvise`, swap off the zvol, ARC 3 GiB; PR #69). Before the fix, the
events clustered from 00:00 to 07:00 UTC with a peak at 02:00, pve-01's 03:00
Berlin backup.

Other pve-01 VMs show no events because their journals do not survive reboots,
not because they had none.

## pve-03: still happening

| VM (on pve-03) | Events since 2026-11-07 | Last |
|---|---|---|
| studio-01 | 14 | 2026-11-20 02:31 UTC |
| immich-01 | 6 | 2026-11-16 |
| nas-02 | 5 | 2026-11-16 |

Every one falls between 02:00 and 03:45 UTC, pve-03's 03:00 Berlin vzdump, and
several VMs often stall in the same minute (2026-11-14 02:29 to 02:30: studio-01
and nas-02), so it is the host, not the guests. On 2026-11-20 at 02:31 the
backup was reading VM 211 (gpu-02, 39 GB, 48 min), which also has **10 GB
pinned for its GPU** that the host can neither reclaim nor move.

pve-03 has none of pve-01's fix:

| | pve-01 (fixed) | pve-03 |
|---|---|---|
| `vm.watermark_scale_factor` | 125 | 10 (default) |
| `vm.min_free_kbytes` | 1,048,576 | 67,584 (default) |
| THP defrag | `defer+madvise` | `madvise` |
| swap | LVM (moved off the zvol) | **zvol** `zd144` |
| VMs + ARC vs RAM | 59.7 + 3 of 62.6 GB | 26.6 + 2 of 31.2 GB, 1 GB free |

And the same signs pve-01 had before its fix (`/proc/vmstat`, 7 weeks uptime):
1.77 million compaction stalls (31% failed), 434,000 direct-reclaim stalls,
34 million pages scanned in direct reclaim, and almost no free 2 to 4 MB
blocks left (buddyinfo orders 9 and 10 at 3 and 0).

## pve-02: same defaults

pve-02 runs with the same kernel defaults (watermark 10, min_free 66 MB, THP
`madvise`). VM 106 logged RCU stalls from 22:36 to 22:53 UTC on 2026-11-18
while pve-02' 23:15 Berlin backup read the other VMs (550 MB/s); see the kernel
6.1.0-55 incident of 2026-11-18 to 11-20 for that night.

## Fix (waits for owner)

The role already does it (`proxmox_host`, tag `memory_headroom`, from PR #69).
This branch adds the values to `host_vars/pve-02.yml` and `pve-03.yml`, scaled
to 32 GB hosts: **`min_free_kbytes` 512 MB** instead of pve-01's 1 GB (pve-03 has
1 GB free, and a 1 GB reserve could push a VM toward the OOM killer).

```bash
cd Ansible
ansible-playbook -i inventory/services.yml playbooks/deploy_proxmox_host.yml \
  --limit pve-02,pve-03 --tags memory_headroom
```

Dry run (`--check --diff`, 2026-11-21) on both: exactly three changes per
host: the two sysctls, the THP defrag file, and an `apt update` (the
`apt_repos` tasks are tagged `always`). It takes effect immediately, with no
reboot and no VM restart. Undo: delete `/etc/sysctl.d/90-memory-headroom.conf`
and `/etc/tmpfiles.d/thp-defrag.conf` and set the old values with `sysctl -w`.

Two role bugs fixed on the way, found by the pve-03 dry run:
- `apt_repos`: disabling `pve-enterprise.sources` failed when the file does
  not exist (pve-03 has none); now checked first, as for `ceph.sources`.
- `apt_repos`: added a second `pve-no-subscription` repo on pve-03, which already
  has one as a `.list` file; now skipped when any source already has it.

## Still open

- **pve-03's swap is on a ZFS zvol**, the setup pve-01 moved away from on 11-06
  (swap on a zvol can deadlock under memory pressure). Moving it needs a spare
  LVM volume or partition on pve-03's boot disk; not done here.
- **pve-03 has no node_exporter**: the Prometheus target `10.10.0.13:9100` is down,
  so there are no host metrics for pve-03 at all (pve-01 and pve-02 have them).
- **Verify after the fix:** stall events on studio-01, immich-01, nas-02 in the
  02:00 to 04:00 UTC window should go to zero within a week, as on pve-01. The
  kernel smoke test logs them as warnings on held hosts every night.

## Applied on pve-03, 2026-11-21 01:43 Berlin (owner: "apply on pve-03 now")

`deploy_proxmox_host.yml --limit pve-03 --tags memory_headroom`: watermark
10 to 125, min_free 66 MB to 512 MB, THP defrag `madvise` to `defer+madvise`,
both files persisted, no duplicate apt source, all 6 VMs running. MemAvailable
fell from 2,810 to 1,328 MB, as expected with the bigger reserve. pve-02 not
applied yet.

**First night (03:00 backup, all VMs):** studio-01 and immich-01, which
stalled on most nights before, logged **no stalls**. No OOM kill on pve-03. The
backup ran through to the last VM.

**nas-02 is a separate problem:** one 41 s soft lockup at 02:15 UTC in
`arc_prune` (ZFS shrinking its cache inside the VM) and an RCU stall at 02:18.
nas-02 has 4 GB RAM, 2 vCPUs, no swap, ZFS ARC capped at 1 GB, and an 18.2 TB
pool (14.6 TB used); at night it receives the nas-01 replication. 6 soft
lockups since 2026-10-15. Options: more RAM or a third vCPU for nas-02 (pve-03
has little free memory), or a smaller ARC. Decision open.
