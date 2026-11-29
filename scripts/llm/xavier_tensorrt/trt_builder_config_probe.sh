# Takes the shared PyTorch/GPU lock exclusively; refuses to run while another cooperating workload holds it.
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'GPU/build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -x -n 9 || { echo 'GPU/build lock is held' >&2; exit 2; }