#!/usr/bin/env bash
# judaya-triage.sh - collect GPU host evidence and print a verdict.
# MIT License. Copyright (c) 2026 Judaya.
#
# Reads only. No sudo, no writes outside the optional --capture tarball,
# no network calls, nothing uploaded.
#
#   bash judaya-triage.sh              # evidence + verdict
#   bash judaya-triage.sh --capture    # also write a tarball for a vendor ticket
#   bash judaya-triage.sh --help
set -u
CAPTURE=0
for a in "$@"; do
  case "$a" in
    --capture) CAPTURE=1 ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $a (try --help)" >&2; exit 2 ;;
  esac
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/judaya-triage.XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT
SEC="$WORK/evidence.txt"
: > "$SEC"
have() { command -v "$1" >/dev/null 2>&1; }
say() { printf '%s\n' "$*" | tee -a "$SEC"; }
sec() { say ""; say "== $* =="; }
run() { # run <label> <cmd...>  (never fails the script)
  local label="$1"; shift
  say "\$ $*"
  if have "$1"; then "$@" 2>&1 | sed 's/^/    /' | tee -a "$SEC"; else say "    (not installed: $1)"; fi
}

# ---------- environment ----------
sec "host"
say "date:      $(date -Is 2>/dev/null || date)"
say "hostname:  $(hostname 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null)"
say "kernel:    $(uname -srm)"
say "user:      $(id -un 2>/dev/null)  (uid $(id -u 2>/dev/null))"
say "in container: $([ -f /.dockerenv ] && echo yes || echo no)$(grep -qaE 'docker|kubepods|lxc' /proc/1/cgroup 2>/dev/null && echo ' (cgroup says container)' || true)"
[ -r /etc/os-release ] && say "distro:    $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"

# ---------- driver and devices ----------
sec "driver"
DRV_VER=""; LIB_VER=""
[ -r /proc/driver/nvidia/version ] && { DRV_VER=$(awk '/Kernel Module/ {print $8}' /proc/driver/nvidia/version 2>/dev/null | head -1); say "kernel module: ${DRV_VER:-unknown}"; } || say "kernel module: /proc/driver/nvidia/version not readable (driver not loaded, or no permission)"
if have nvidia-smi; then
  LIB_VER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 | tr -d ' ')
  say "nvidia-smi driver_version: ${LIB_VER:-none reported}"
else
  say "nvidia-smi: not installed"
fi
say "/dev/nvidia*: $(ls -1 /dev/nvidia* 2>/dev/null | tr '\n' ' ' || true)"
say "libnvidia-ml: $(ldconfig -p 2>/dev/null | awk '/libnvidia-ml\.so/ {print $NF; exit}' || echo 'not in ldconfig cache')"

sec "gpus"
if have nvidia-smi && nvidia-smi -L >/dev/null 2>&1; then
  nvidia-smi -L 2>&1 | sed 's/^/    /' | tee -a "$SEC"
  say ""
  say "\$ nvidia-smi --query-gpu=index,name,serial,uuid,pci.bus_id,memory.total,memory.used,ecc.mode.current,temperature.gpu,clocks_throttle_reasons.active --format=csv"
  nvidia-smi --query-gpu=index,name,serial,uuid,pci.bus_id,memory.total,memory.used,ecc.mode.current,temperature.gpu,clocks_throttle_reasons.active --format=csv 2>&1 | sed 's/^/    /' | tee -a "$SEC"
  say ""
  say "\$ nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv"
  nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv 2>&1 | sed 's/^/    /' | tee -a "$SEC"
else
  say "nvidia-smi cannot see a device."
fi

# ---------- kernel log: Xid and friends ----------
sec "kernel log (Xid, NVRM, OOM)"
XIDLOG="$WORK/xid.txt"
if have dmesg && dmesg -T >/dev/null 2>&1; then
  dmesg -T 2>/dev/null | grep -iE 'NVRM|Xid|nvrm|xid' > "$XIDLOG" || true
elif [ -r /var/log/kern.log ]; then
  grep -iE 'NVRM|Xid' /var/log/kern.log > "$XIDLOG" || true
else
  : > "$XIDLOG"
  say "cannot read the kernel log as this user (try: sudo dmesg -T | grep -i xid)"
fi
if [ -s "$XIDLOG" ]; then
  tail -n 20 "$XIDLOG" | sed 's/^/    /' | tee -a "$SEC"
  say ""
  say "Xid codes seen, with counts:"
  grep -oE 'Xid[^:]*: ?[0-9]+|Xid \(PCI' "$XIDLOG" | grep -oE '[0-9]+$' | sort -n | uniq -c | sed 's/^/    /' | tee -a "$SEC"
else
  say "no NVRM or Xid lines in the readable kernel log"
fi
OOMHITS=$(grep -icE 'out of memory|oom-kill|Killed process' /var/log/kern.log 2>/dev/null || echo 0)
say "OOM-killer lines in kern.log: $OOMHITS"

# ---------- shared memory (the DataLoader family) ----------
sec "shared memory"
say "df -h /dev/shm: $(df -h /dev/shm 2>/dev/null | awk 'NR==2 {print $2" total, "$4" free"}' || echo unknown)"
say "/dev/shm size limit: $(cat /sys/fs/cgroup/dev/shm 2>/dev/null || echo 'not set by cgroup')"
say "ulimit -l (locked memory): $(ulimit -l 2>/dev/null)"

# ---------- DCGM, if the host already has it ----------
sec "DCGM"
if have dcgmi; then
  run "dcgmi discovery -l" dcgmi discovery -l
  run "dcgmi health -c" dcgmi health -c
else
  say "dcgmi not installed (DCGM is Apache-2.0; install it if you want health checks here)"
fi
have gpustat && run "gpustat -a" gpustat -a

# ---------- PCIe ----------
sec "pcie"
if have lspci; then
  lspci -nn 2>/dev/null | grep -iE 'nvidia|3d controller|vga' | sed 's/^/    /' | tee -a "$SEC"
else
  say "lspci not installed"
fi
for f in /sys/bus/pci/devices/*/current_link_speed; do
  d=$(dirname "$f"); cls=$(cat "$d/class" 2>/dev/null)
  case "$cls" in 0x030000|0x030200) say "    $(basename "$d"): $(cat "$f" 2>/dev/null) x$(cat "$d/current_link_width" 2>/dev/null)";; esac
done 2>/dev/null

# ---------- verdict ----------
sec "verdict"
verdict() { say "VERDICT: $*"; }
CODES=$(grep -oE 'Xid[^:]*: ?[0-9]+' "$XIDLOG" 2>/dev/null | grep -oE '[0-9]+$' | sort -n | uniq | tr '\n' ' ')
GPU_COUNT=$(nvidia-smi -L 2>/dev/null | grep -c '^GPU' || true)

if have nvidia-smi && nvidia-smi -L >/dev/null 2>&1; then
  say "driver and devices answer normally."
else
  if [ -n "$DRV_VER" ] && [ -n "$LIB_VER" ] && [ "$DRV_VER" != "$LIB_VER" ]; then
    verdict "driver/library version mismatch: kernel module $DRV_VER, userspace library $LIB_VER. Reboot or reload the module; a half-upgraded driver looks exactly like a dead GPU."
  elif [ -n "$DRV_VER" ] && [ -z "$LIB_VER" ]; then
    verdict "the kernel module is loaded but nvidia-smi is missing or broken. Check that the driver package and the CUDA userspace packages came from the same install."
  elif [ -z "$DRV_VER" ] && ls /dev/nvidia0 >/dev/null 2>&1; then
    verdict "device nodes exist but the kernel module is not loaded. modprobe nvidia, then check dmesg for why it refused."
  elif [ -z "$DRV_VER" ]; then
    verdict "no NVIDIA kernel module and no usable nvidia-smi: this host cannot see a GPU at all. In a container, that is almost always device access (--gpus / runtimeClassName), not a broken driver."
  else
    verdict "nvidia-smi failed for a reason not covered above; read the driver and kernel log sections."
  fi
fi

case " $CODES " in
  *" 79 "*) verdict "Xid 79 (GPU has fallen off the bus) is present. Capture before you reboot: this is a hardware or power-path fault and the evidence dies with the reboot." ;;
esac
case " $CODES " in
  *" 119 "*|*" 120 "*) verdict "Xid 119/120 (GSP or hardware) is present. Capture the full log and the GPU serial now; the same serial recurring within hours points at the card, not the workload." ;;
esac
case " $CODES " in
  *" 48 "*) verdict "Xid 48 (double-bit ECC) is present. Drain the card and run a memory test; expect a replacement." ;;
esac
case " $CODES " in
  *" 31 "*) verdict "Xid 31 is an application fault: a kernel touched memory it does not own. Reproduce under CUDA_LAUNCH_BLOCKING=1 and compute-sanitizer before changing any driver setting." ;;
esac
case " $CODES " in
  *" 13 "*|*" 43 "*) verdict "Xid 13/43 means an application triggered a GPU exception. The stack trace names the kernel; the bug is in the workload." ;;
esac

if [ "$CAPTURE" = "1" ]; then
  STAMP=$(date +%Y%m%dT%H%M%S 2>/dev/null || echo unknown)
  SERIAL=$(nvidia-smi --query-gpu=serial --format=csv,noheader 2>/dev/null | head -1 | tr -d ' ' || true)
  OUT="judaya-capture-${SERIAL:-noserial}-${STAMP}.tar.gz"
  { nvidia-smi -q 2>/dev/null; lspci -vv 2>/dev/null | grep -iA20 nvidia; } > "$WORK/full.txt" 2>&1
  tar -czf "$OUT" -C "$WORK" evidence.txt full.txt 2>/dev/null && say "" && say "capture written: $(pwd)/$OUT"
fi

say ""
say "Nothing was uploaded. Send the evidence above, or the capture tarball, with your ticket."
say "More checks per error class: https://judayakah.github.io/errors/"
