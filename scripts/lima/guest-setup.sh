#!/usr/bin/env bash
set -euo pipefail
worktree=$1
on_guest=$2
version=2026.11.12
case $(uname -m) in
  aarch64) arch=arm64; sha=9a125763f8445ea28d2da0e943fe5ad7d81b397d78f173cc07c1cc18ee2bee47 ;;
  x86_64) arch=x64; sha=4b029e19afc575875a4962dfe5d5e31cc93ab0317242768d0234adec219d3e14 ;;
  *) echo 'Unsupported architecture' >&2; exit 1 ;;
esac
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential pkg-config git curl ca-certificates xz-utils zstd uidmap podman bubblewrap fuse-overlayfs clang libclang-dev nftables passt
if ! grep -q "^$(id -un):" /etc/subuid; then sudo usermod --add-subuids 100000-165535 "$(id -un)"; fi
if ! grep -q "^$(id -un):" /etc/subgid; then sudo usermod --add-subgids 100000-165535 "$(id -un)"; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "https://github.com/jdx/mise/releases/download/v${version}/mise-v${version}-linux-${arch}.tar.gz" -o "$tmp/mise.tar.gz"
printf '%s  %s\n' "$sha" "$tmp/mise.tar.gz" | sha256sum -c -
tar -xzf "$tmp/mise.tar.gz" -C "$tmp"
mkdir -p "$HOME/.local/bin"
install -m 755 "$tmp/mise/bin/mise" "$HOME/.local/bin/mise"
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"
if [[ $on_guest == 1 ]]; then touch "$HOME/.noko-target-on-guest-disk"; else rm -f "$HOME/.noko-target-on-guest-disk"; fi
# shellcheck disable=SC1091
source "$worktree/scripts/lima/guest-env.sh"
cd "$worktree"
mise trust "$worktree/mise.toml"
mise install
mise exec -- cargo fetch --locked
{
  printf 'mise=%s\n' "$(mise --version | awk '{print $1}')"
  printf 'rust=%s\n' "$(mise exec -- rustc --version)"
  printf 'lock=%s\n' "$(sha256sum Cargo.lock | awk '{print $1}')"
  printf 'rev=%s\n' "$(git -c safe.directory="$worktree" rev-parse HEAD)"
  printf 'target_on_guest=%s\n' "$on_guest"
} > "$HOME/.noko-provisioned"
