# shellcheck shell=bash
# 60-storage.sh - STG group (tier 2): NVMe throughput (fio when installed, else dd with O_DIRECT), fstrim, SMART, filesystem state.
# The benchmark file lives in /var/tmp (the root ext4, same NVMe), is $func.io_mib MiB (default 256) and is removed by a deferred cleanup.
# Thresholds are floors at about 40 % of the measured KIOXIA EXCERIA G2 on PCIe Gen3 x4 (1.4 GB/s read and write, report 24 board runs).

stg_file() { printf '/var/tmp/xvf-io.bin'; }
# stg_bench LABEL MODE (seqw|seqr|randr): MB/s (or IOPS for randr) as a single number, "ERR text" on failure
stg_bench() {
  local mode=$2 f n o v u
  f=$(stg_file); n=$(bl func.io_mib || echo 256)
  if command -v fio >/dev/null 2>&1; then
    case $mode in
      seqw) o=$(timeout 90 fio --name=xvf --filename="$f" --size="${n}M" --direct=1 --rw=write --bs=1M --ioengine=libaio --iodepth=8 --end_fsync=1 --output-format=json 2>&1) &&
        jq -r '.jobs[0].write.bw_bytes / 1000000 | floor' <<<"$o" ;;
      seqr) o=$(timeout 90 fio --name=xvf --filename="$f" --size="${n}M" --direct=1 --rw=read --bs=1M --ioengine=libaio --iodepth=8 --output-format=json 2>&1) &&
        jq -r '.jobs[0].read.bw_bytes / 1000000 | floor' <<<"$o" ;;
      randr) o=$(timeout 90 fio --name=xvf --filename="$f" --size="${n}M" --direct=1 --rw=randread --bs=4k --ioengine=libaio --iodepth=32 --runtime=10 --time_based --output-format=json 2>&1) &&
        jq -r '.jobs[0].read.iops | floor' <<<"$o" ;;
    esac || echo "ERR fio: ${o:0:120}"
    return 0
  fi
  case $mode in
    seqw) o=$(timeout 90 dd if=/dev/zero of="$f" bs=1M count="$n" oflag=direct conv=fsync 2>&1 | tail -n1) ;;
    seqr) o=$(timeout 90 dd if="$f" of=/dev/null bs=1M iflag=direct 2>&1 | tail -n1) ;;
    randr) echo "NA (no fio: random 4k needs fio)"; return 0 ;;
  esac
  v=$(awk '{ print $(NF - 1) }' <<<"$o"); u=$(awk '{ print $NF }' <<<"$o")
  [[ $v =~ ^[0-9.]+$ ]] && mbps_of "$v" "$u" || echo "ERR dd: ${o:0:120}"
}
stg_trim() { timeout 120 fstrim -v / 2>&1; }
stg_smart() { nvme smart-log /dev/nvme0 -o json 2>/dev/null | jq -r '"critical_warning=\(.critical_warning) temp_k=\(.temperature) percent_used=\(.percent_used) media_errors=\(.media_errors) unsafe_shutdowns=\(.unsafe_shutdowns) avail_spare=\(.avail_spare)"'; }
stg_health() { smartctl -H /dev/nvme0 2>&1; }
stg_dumpe2fs() { dumpe2fs -h /dev/nvme0n1p1 2>&1; }
stg_free_mib() { df -Pm /var/tmp | awk 'NR == 2 { print $4 }'; }

cln_STG() { rm -f "$(stg_file)"; }

# STG-01: sequential write/read throughput of the root NVMe (fio short, dd fallback), random read IOPS when fio is there
ft_STG_01() {
  local free n w r rr minw minr
  need_root || return 0
  n=$(bl func.io_mib) || n=256
  xrun free stg_free_mib
  [[ ${free:-0} -gt $((n * 3)) ]] || { bad "only ${free:-?} MiB free in /var/tmp for a $n MiB test file"; return 0; }
  defer rm -f "$(stg_file)"
  minw=$(bl storage.seq_write_min_mbps) || minw=500
  minr=$(bl storage.seq_read_min_mbps) || minr=600
  xrun w stg_bench seqw seqw
  [[ $w =~ ^[0-9.]+$ ]] || { bad "write benchmark failed: $w"; return 0; }
  ge "$w" "$minw" && ok "sequential write $w MB/s (>= $minw)" || bad "sequential write $w MB/s < $minw MB/s"
  xrun r stg_bench seqr seqr
  [[ $r =~ ^[0-9.]+$ ]] || { bad "read benchmark failed: $r"; return 0; }
  ge "$r" "$minr" && ok "sequential read $r MB/s (>= $minr)" || bad "sequential read $r MB/s < $minr MB/s"
  xrun rr stg_bench randr randr
  [[ $rr =~ ^[0-9.]+$ ]] && info "random 4k read $rr IOPS (fio)" || info "random 4k read: $rr"
}

# STG-02: fstrim of the root filesystem succeeds and reports a size
ft_STG_02() {
  local o rc
  need_root || return 0
  xrun o stg_trim; rc=$?
  [[ $o == *"trimmed"* ]] && ok "fstrim -v /: ${o##*: }" || bad "fstrim failed (rc $rc): ${o:0:160}"
}

# STG-03: SMART health of the NVMe: PASSED, no critical warning, no media errors, wear and temperature within limits
ft_STG_03() {
  local h s cw me pu tk us seen
  need_root || return 0
  xrun h stg_health
  [[ $h == *PASSED* ]] && ok "smartctl: overall health PASSED" || bad "smartctl health: ${h: -100}"
  xrun s stg_smart
  cw=$(stat_field "$s" critical_warning); me=$(stat_field "$s" media_errors); pu=$(stat_field "$s" percent_used); tk=$(stat_field "$s" temp_k); us=$(stat_field "$s" unsafe_shutdowns)
  [[ -n $cw ]] || { bad "nvme smart-log unavailable: ${s:0:100}"; return 0; }
  [[ $cw == 0 && $me == 0 ]] && ok "critical_warning=0 media_errors=0" || bad "critical_warning=$cw media_errors=$me"
  lt "$pu" "$(bl nvme.pct_used_warn || echo 80)" && ok "wear $pu% used" || bad "wear $pu% used"
  lt "$((tk - 273))" 70 && ok "temperature $((tk - 273)) C" || bad "NVMe at $((tk - 273)) C"
  if seen=$(bl nvme.unsafe_shutdowns_seen); then
    info "unsafe shutdowns: $us (recorded baseline $seen: each hard power cycle adds one)"
    ((us <= seen + 10)) || warn "unsafe shutdown count $us is far above the recorded $seen: unclean power-offs since the baseline"
  else
    info "unsafe shutdowns: $us (no recorded baseline: run capture_baseline.sh to compare)"
  fi
}

# STG-04: the root filesystem is clean and mounted read-write with no recorded errors
ft_STG_04() {
  local o
  need_root || return 0
  xrun o stg_dumpe2fs
  [[ $o == *"Filesystem state:"*clean* ]] && ok "ext4 state clean" || bad "ext4 state: $(grep 'Filesystem state' <<<"$o")"
  [[ $o != *"FS Error count"* ]] && ok "no recorded filesystem errors" || bad "$(grep -E 'FS Error count|First error' <<<"$o" | head -n2 | tr '\n' ' ')"
  root_info
  [[ ,${ROOT_OPTS:-}, == *,rw,* ]] && ok "root mounted rw (${ROOT_OPTS})" || bad "root not mounted rw: '${ROOT_OPTS:-}'"
}
