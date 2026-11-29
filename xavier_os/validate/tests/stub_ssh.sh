#!/usr/bin/env bash
# stub_ssh.sh - test double for `ssh` (XV_SSH_CMD): drops the ssh options and the host and runs the remote command LOCALLY, against the fixture tree
#   named by XAVIER_VALIDATE_ROOT. Purpose: run capture_baseline.sh end to end without a board. STUB_EXTRA (optional) is printed after the command, to
#   play a board that answers with junk. Used only by tests/run_tests.sh; never contacts a network.
while [[ ${1:-} == -* ]]; do
  case $1 in -o | -i) shift 2 ;; *) shift ;; esac
done
shift # the host
bash -c "$*"
rc=$?
[[ -z ${STUB_EXTRA:-} ]] || printf '%b\n' "$STUB_EXTRA"
exit "$rc"
