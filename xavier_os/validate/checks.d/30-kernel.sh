# shellcheck shell=bash
# 30-kernel.sh - KERN group: release, taint, oops, cmdline, signatures and the kernel features systemd and Omarchy need.

chk_KERN_01() {
  local want
  want=$(blr kernel.release) || return 0
  eq "kernel release" "$(rv /proc/sys/kernel/osrelease)" "$want"
}

chk_KERN_02() {
  local t mask
  t=$(rv /proc/sys/kernel/tainted) || { na "no /proc/sys/kernel/tainted"; return 0; }
  mask=$(bl kernel.taint_allowed_mask) || mask=0
  if (((t & ~mask) == 0)); then ok "tainted=$t (allowed mask $mask)"; else bad "tainted=$t, bits outside the allowed mask $mask (see Documentation/admin-guide/tainted-kernels)"; fi
}

chk_KERN_03() {
  local d n
  need_root || return 0
  xcache d dmesg || { na "dmesg unreadable or not installed"; return 0; }
  n=$(count_matches "$d" 'BUG:|kernel BUG|Oops|Call trace:|Unable to handle kernel|Internal error:|Kernel panic|RIP: |rcu: INFO: rcu_(sched|preempt) (self-)?detected stall')
  ((n == 0)) && ok "no oops/BUG/call trace/panic in dmesg" || bad "$n oops/BUG/call-trace lines in dmesg: $(printf '%s\n' "$d" | grep -E 'BUG:|Oops|Call trace:|Unable to handle kernel|Kernel panic' | head -2 | tr '\n' ' ')"
}

chk_KERN_04() {
  local t exp forb
  exp=$(blr kernel.cmdline_expect) || return 0
  forb=$(bl kernel.cmdline_forbid) || forb=
  for t in $exp; do cmdline_has "$t" || bad "cmdline lacks '$t'"; done
  for t in $forb; do ! cmdline_has "$t" || bad "cmdline has forbidden '$t'"; done
  settle "cmdline matches the expected tokens: $(cmdline)"
}

chk_KERN_05() {
  local se want m n=0
  se=$(rv /sys/module/module/parameters/sig_enforce) || se=
  [[ $se == Y ]] && ok "module signature enforcement on (sig_enforce=Y)" || bad "sig_enforce is '${se:-absent}', expected Y"
  want=$(blr kernel.module_signer) || return 0
  while read -r m _; do
    [[ -n $m ]] || continue
    n=$((n + 1))
    ((n <= 3)) || break
    local o
    XV_ERR=0 xrun o modinfo -F signer "$m" || { na "modinfo not available"; break; }
    [[ $o == "$want" ]] && ok "module $m signed by '$o'" || bad "module $m signer '$o' != '$want'"
  done <"$R/proc/modules"
  ((n > 0)) || na "no loaded modules to sample"
}

chk_KERN_06() {
  local c fs
  c=$(rf /sys/fs/cgroup/cgroup.controllers) || { bad "/sys/fs/cgroup/cgroup.controllers missing: no cgroup v2 unified hierarchy"; return 0; }
  fs=$(rf /proc/self/mountinfo | awk '$5=="/sys/fs/cgroup"{for(i=1;i<=NF;i++) if($i=="-") print $(i+1)}' | tail -n1)
  [[ $fs == cgroup2 ]] || bad "/sys/fs/cgroup is '${fs:-not mounted}', expected cgroup2"
  for t in cpu memory io pids; do word_in "$t" "$c" || bad "cgroup v2 controller $t not available (have: $c)"; done
  settle "cgroup v2 mounted, controllers: $c"
}

chk_KERN_07() {
  have_path /proc/sys/net/core/bpf_jit_enable && ok "BPF JIT sysctl present" || bad "no /proc/sys/net/core/bpf_jit_enable (CONFIG_BPF_JIT off)"
  if is_ml; then
    have_path /sys/kernel/btf/vmlinux || bad "no /sys/kernel/btf/vmlinux (CONFIG_DEBUG_INFO_BTF off)"
    have_path /sys/fs/bpf || bad "no /sys/fs/bpf (bpffs not mounted)"
  else
    info "stock 5.10: BPF LSM and cgroup firewalling are known to be missing (systemd 262 says so at boot)"
  fi
}

chk_KERN_08() {
  local p
  for p in cpu memory io; do have_path /proc/pressure/$p || bad "no /proc/pressure/$p (PSI off: systemd-oomd cannot work)"; done
  settle "PSI cpu/memory/io present"
}

chk_KERN_09() {
  local a sw
  a=$(rf /sys/block/zram0/comp_algorithm) || { bad "no /sys/block/zram0 (zram not set up)"; return 0; }
  [[ $a == *"[zstd]"* ]] && ok "zram0 uses zstd" || bad "zram0 algorithms: '$a' (zstd not selected; known gap on 6.18, report 14 7.7 item 4)"
  sw=$(rf /proc/swaps)
  [[ $sw == *zram0* ]] && ok "zram0 is active swap" || bad "zram0 is not active swap"
}

chk_KERN_10() {
  local n m
  for n in user mnt net pid uts ipc cgroup; do have_path /proc/self/ns/$n || bad "no /proc/self/ns/$n"; done
  m=$(rv /proc/sys/user/max_user_namespaces) || m=0
  ((m > 0)) || bad "user.max_user_namespaces=$m (browser sandbox/podman/flatpak need > 0)"
  settle "namespaces available, max_user_namespaces=$m"
}

chk_KERN_11() {
  local l
  l=$(rv /sys/kernel/security/lockdown) || { na "no /sys/kernel/security/lockdown (securityfs not mounted or lockdown not built)"; return 0; }
  case $l in
    *"[none]"*) warn "lockdown is none (stage 0 of report 12 6.3: add lockdown=integrity once modules are signed and /dev/mem is not needed)" ;;
    *) ok "lockdown: $l" ;;
  esac
}

chk_KERN_12() {
  local o tot max secs
  xrun o systemd-analyze || { na "systemd-analyze not available"; return 0; }
  max=$(bl kernel.startup_max_s) || max=90
  [[ $o == *"Startup finished"* ]] || { bad "boot has not finished: $(printf '%s' "$o" | head -1)"; return 0; }
  tot=${o#*= }; tot=${tot%%$'\n'*}
  secs=$(printf '%s\n' "$tot" | awk '{t=0; for(i=1;i<=NF;i++){ if($i ~ /min$/){sub(/min/,"",$i); t+=$i*60} else if($i ~ /ms$/){sub(/ms/,"",$i); t+=$i/1000} else if($i ~ /s$/){sub(/s/,"",$i); t+=$i} } print t}')
  lt "$secs" "$max" && ok "boot took ${secs}s (limit ${max}s)" || bad "boot took ${secs}s, limit ${max}s"
}

chk_KERN_13() {
  local m c a want rc
  want=$(blr dt.model) || return 0
  m=$(rv /proc/device-tree/model) || m=
  [[ $m == "$want" ]] && ok "device-tree model '$m'" || bad "device-tree model '$m' != '$want'"
  c=$(tr '\0' ' ' <"$R/proc/device-tree/compatible" 2>/dev/null)
  [[ $c == *"$(bl dt.compatible)"* ]] && ok "compatible: $c" || bad "compatible '$c' lacks $(bl dt.compatible)"
  xrun a uname -m
  rc=$?
  if ((rc == 127)); then na "uname -m not available"; elif [[ $a == aarch64 ]]; then ok "aarch64"; else bad "uname -m is '$a'"; fi
}
