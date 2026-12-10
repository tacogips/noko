#!/usr/bin/env bash
set -euo pipefail
root=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
instance=noko-verify
worktree=$root
primary_git='' vemna=''
build_dir=''
cpus=4 memory=8GiB disk=40GiB lima_home='' mode='' on_guest=0
while (($#)); do
  case $1 in
    --lima-home|--instance|--worktree|--primary-git|--vemna|--build-dir|--cpus|--memory|--disk)
      (($# >= 2)) || { echo "Missing value for $1" >&2; exit 2; }
      case $1 in
        --lima-home) lima_home=$2;; --instance) instance=$2;; --worktree) worktree=$2;; --primary-git) primary_git=$2;;
        --vemna) vemna=$2;; --build-dir) build_dir=$2;; --cpus) cpus=$2;; --memory) memory=$2;; --disk) disk=$2;;
      esac
      shift 2;;
    --check|--apply) [[ -z $mode ]] || { echo 'Choose one mode' >&2; exit 2; }; mode=${1#--}; shift;;
    --target-on-guest-disk) on_guest=1; shift;;
    *) echo "Unknown argument: $1" >&2; exit 2;;
  esac
done
[[ -n $lima_home && -n $mode ]] || { echo '--lima-home and --check or --apply are required' >&2; exit 2; }
if [[ $mode == apply && ${NOKO_LIMA_PROVISION:-} != 1 ]]; then echo 'Refusing --apply: set NOKO_LIMA_PROVISION=1' >&2; exit 1; fi
common=$(git -C "$worktree" rev-parse --git-common-dir)
if [[ -z $primary_git ]]; then
  if [[ $common == /* ]]; then primary_git=$(cd "$common" && pwd -P); else primary_git=$(cd "$worktree/$common" && pwd -P); fi
fi
if [[ -z $vemna ]]; then
  vemna=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["vemna"]["path"])' "$worktree/testdata/audit/trees.json")
  if [[ $vemna == '<VEMNA_ROOT>' ]]; then
    echo 'The audit fixture contains <VEMNA_ROOT>; supply an absolute path with --vemna.' >&2
    exit 2
  fi
fi
build_dir=${build_dir:-$HOME/.builds/noko-lima/$instance}
for path in "$lima_home" "$worktree" "$primary_git" "$vemna" "$build_dir"; do [[ $path == /* ]] || { echo "Path must be absolute: $path" >&2; exit 2; }; done
export LIMA_HOME=$lima_home
info=$(limactl list --json "$instance")
[[ -n $info ]] || { echo "Instance missing: $instance" >&2; exit 1; }
# QEMU images may explicitly forbid 9p; retain their supported mount type.
mount_type=$(printf '%s' "$info" | python3 -c 'import json,sys; c=json.load(sys.stdin)["config"]; print(c.get("mountType") or ("reverse-sshfs" if "9p" in c.get("mountTypesUnsupported",[]) else "9p"))')
check() {
  printf '%s\n' "$info" | python3 -c '
import json,sys
v=json.load(sys.stdin); c=v["config"]
print("instance:",v["name"],"status:",v["status"],"cpus:",v["cpus"],"memory:",v["memory"],"disk:",v["disk"])
print("mount type:",c.get("mountType")); print("mounts:",json.dumps(c.get("mounts",[])))
def size(s):
 import re
 m=re.fullmatch(r"(\d+)(GiB|MiB|KiB|B)",s); return int(m[1])*{"GiB":2**30,"MiB":2**20,"KiB":2**10,"B":1}[m[2]]
expected=[(sys.argv[4],sys.argv[4],False),(sys.argv[5],sys.argv[5],False),(sys.argv[6],sys.argv[6],False),(sys.argv[7],"/mnt/noko-build",True)]
actual=[(m.get("location"),m.get("mountPoint",m.get("location")),m.get("writable",False)) for m in c.get("mounts",[])]
if v["status"]!="Running" or v["cpus"]!=int(sys.argv[1]) or v["memory"]!=size(sys.argv[2]) or v["disk"]<size(sys.argv[3]) or actual!=expected: sys.exit(1)
' "$cpus" "$memory" "$disk" "$worktree" "$primary_git" "$vemna" "$build_dir" || return 1
  local hash rev
  hash=$(shasum -a 256 "$worktree/Cargo.lock" | awk '{print $1}')
  rev=$(git -C "$worktree" rev-parse HEAD)
  limactl shell "$instance" -- bash -s -- "$worktree" "$hash" "$rev" "$on_guest" <<'GUEST'
set -euo pipefail
worktree=$1 hash=$2 rev=$3 target=$4
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"
source "$worktree/scripts/lima/guest-env.sh"
cd "$worktree"
mise --version
mise doctor
mise exec -- rustc --version
mise exec -- cargo --version
mise exec -- cargo nextest --version
test -d "$HOME/.cargo/registry"
cat "$HOME/.noko-provisioned"
test "$(mise --version | awk '{print $1}')" = 2026.11.12
grep -Fx "mise=2026.11.12" "$HOME/.noko-provisioned"
grep -Fx "rust=$(mise exec -- rustc --version)" "$HOME/.noko-provisioned"
grep -Fx "lock=$hash" "$HOME/.noko-provisioned"
grep -Fx "rev=$rev" "$HOME/.noko-provisioned"
grep -Fx "target_on_guest=$target" "$HOME/.noko-provisioned"
GUEST
}
if [[ $mode == check ]]; then check; exit; fi
if check; then echo 'Provision already matches; no changes made.'; exit 0; fi
mkdir -p "$build_dir"
status=$(printf '%s' "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])')
if [[ $status == Running ]]; then limactl stop "$instance"; fi
# JSON is valid yq syntax; encode paths without shell interpolation into the expression.
expression=$(python3 -c '
import json,sys
c,mem,disk,mt,w,g,v,b=sys.argv[1:]
q=json.dumps
mounts=[{"location":p,"mountPoint":p,"writable":False} for p in (w,g,v)]+[{"location":b,"mountPoint":"/mnt/noko-build","writable":True}]
print(".plain = false | .cpus = "+c+" | .memory = "+q(mem)+" | .disk = "+q(disk)+" | .mountType = "+q(mt)+" | .mounts = "+q(mounts))
' "$cpus" "$memory" "$disk" "$mount_type" "$worktree" "$primary_git" "$vemna" "$build_dir")
# Never ask Lima to shrink an existing disk.
current_disk=$(printf '%s' "$info" | python3 -c 'import json,sys;print(json.load(sys.stdin)["disk"])')
requested_disk=$(python3 -c 'import re,sys; m=re.fullmatch(r"(\d+)(GiB|MiB|KiB|B)",sys.argv[1]); print(int(m[1])*{"GiB":2**30,"MiB":2**20,"KiB":2**10,"B":1}[m[2]])' "$disk")
if (( current_disk > requested_disk )); then expression=${expression/".disk = \"$disk\""/".disk = \"${current_disk}B\""}; fi
limactl edit --tty=false "$instance" --set "$expression"
limactl start "$instance"
limactl copy "$worktree/scripts/lima/guest-setup.sh" "$instance:/tmp/noko-guest-setup.sh"
limactl shell "$instance" -- bash /tmp/noko-guest-setup.sh "$worktree" "$on_guest"
info=$(limactl list --json "$instance")
check
