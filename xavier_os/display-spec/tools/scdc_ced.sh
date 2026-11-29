#!/bin/bash
# prints per-channel SCDC character-error counters (reg 0x50..0x55; bit15 = valid)
ced() { local b; b=($(sudo i2ctransfer -y 5 w1@0x54 0x50 r6@0x54 2>&1)); 
  for c in 0 1 2; do lo=$((b[c*2])); hi=$((b[c*2+1])); printf "ch%d=%s%d " $c $([ $((hi&0x80)) -ne 0 ] && echo v || echo -) $(( ((hi&0x7f)<<8)|lo )); done; echo; }
for i in $(seq 1 ${1:-4}); do echo "$(date +%T) $(ced) flags0=$(sudo i2cget -y 5 0x54 0x40 b) cfg=$(sudo i2cget -y 5 0x54 0x20 b)"; sleep ${2:-5}; done
