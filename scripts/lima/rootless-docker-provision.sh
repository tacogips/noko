#!/usr/bin/env bash
# Provision rootless Docker in the dedicated Lima verification guest.
# Guest prerequisites: preallocated subordinate UID/GID ranges of at least
# 65536 IDs for the login user, and Debian's docker.io contrib layout. This
# script verifies ranges but does not allocate them; it supplies the Debian
# contrib/docker symlink when the package lacks it.
set -euo pipefail
: "${LIMA_HOME:?Set LIMA_HOME to the Lima instance directory}"
instance=${NOKO_LIMA_INSTANCE:-noko-verify}
[[ $instance == noko-verify ]] || { echo 'Refusing to provision a different guest' >&2; exit 1; }
limactl shell "$instance" -- bash -s <<'GUEST'
set -euo pipefail
exec 9>/tmp/noko-verify-provision.lock
flock -x 9
printf 'provisioned_at=%s\n' "$(date -u +%FT%TZ)"
printf 'kernel=%s\n' "$(uname -a)"
printf 'user=%s uid=%s\n' "$(id -un)" "$(id -u)"
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io uidmap dbus-user-session rootlesskit slirp4netns fuse-overlayfs
user=$(id -un)
for file in /etc/subuid /etc/subgid; do
  if ! sudo awk -F: -v user="$user" '$1 == user && $3 >= 65536 { found=1 } END { exit !found }' "$file"; then
    echo "Missing subordinate ID range for $user in $file" >&2
    exit 1
  fi
done
loginctl enable-linger "$user"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
if [[ ! -e /usr/share/docker.io/contrib/docker ]]; then
  sudo ln -s /usr/bin/docker /usr/share/docker.io/contrib/docker
fi
export PATH="/usr/share/docker.io/contrib:$PATH"
command -v dockerd-rootless-setuptool.sh
if ! systemctl --user is-enabled docker.service >/dev/null 2>&1; then
  dockerd-rootless-setuptool.sh install --force
fi
# A user D-Bus socket is needed for rootless Docker to create systemd scopes.
# Without it Docker silently reports cgroup driver "none" and ignores limits.
mkdir -p "$HOME/.config/systemd/user/docker.service.d"
cat > "$HOME/.config/systemd/user/docker.service.d/noko-dbus.conf" <<EOF
[Unit]
Requires=dbus.socket
After=dbus.socket

[Service]
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
EOF
systemctl --user daemon-reload
systemctl --user start dbus.socket
# Preserve other daemon settings while selecting the delegated systemd driver.
mkdir -p "$HOME/.config/docker"
python3 - "$HOME/.config/docker/daemon.json" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
config = json.loads(path.read_text()) if path.exists() else {}
opts = config.get("exec-opts", [])
if not isinstance(opts, list) or not all(isinstance(opt, str) for opt in opts):
    raise ValueError("daemon.json exec-opts must be a list of strings")
config["exec-opts"] = [opt for opt in opts if not opt.startswith("native.cgroupdriver=")]
config["exec-opts"].append("native.cgroupdriver=systemd")
path.write_text(json.dumps(config, indent=2) + "\n")
PY
systemctl --user enable docker.service
systemctl --user restart docker.service
docker --version
dpkg-query -W docker.io uidmap dbus-user-session rootlesskit slirp4netns fuse-overlayfs
env DOCKER_HOST="unix://$XDG_RUNTIME_DIR/docker.sock" docker info --format '{{json .SecurityOptions}}'
info=$(env DOCKER_HOST="unix://$XDG_RUNTIME_DIR/docker.sock" docker info --format '{{json .}}')
python3 -c 'import json,sys; d=json.load(sys.stdin); keys=("CgroupDriver", "MemoryLimit", "SwapLimit", "CpuCfsQuota", "PidsLimit"); print("cgroup_capabilities=" + str({k: d[k] for k in keys})); assert d["CgroupDriver"] == "systemd" and all(d[k] for k in keys[1:])' <<< "$info"
# The media image is preloaded by the matrix setup; never pull from a registry.
image=sha256:8896531dd8f149172deec1d5b43779726ac055ca6a7f7935a06649d9a40e7d5d
printf 'checking rootless Docker container with network=none and resource limits\n'
env DOCKER_HOST="unix://$XDG_RUNTIME_DIR/docker.sock" docker run --rm --pull=never --network=none \
  --cpus=1 --memory=512m --memory-swap=512m --pids-limit=128 \
  --entrypoint=/usr/bin/ffmpeg "$image" -version
GUEST
