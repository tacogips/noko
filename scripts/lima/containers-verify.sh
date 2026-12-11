#!/usr/bin/env bash
set -uo pipefail
root=$1 out=$2
cd "$root" || exit 2
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"
source "$root/scripts/lima/guest-env.sh"
mkdir -p "$out" || exit 2
status=0
run() {
  local name=$1 rc; shift
  { printf '%q ' "$@"; printf '\n'; "$@"; rc=$?; printf 'EXIT_STATUS=%s\n' "$rc"; } >"$out/$name.log" 2>&1
  ((rc == 0)) || status=1
  printf '%s: %s\n' "$name" "$(tail -n 1 "$out/$name.log")"
}
false_reason() { printf "%s\n" "$*"; return 1; }
build_image() {
  local mode=$1 dir=$2 name revision
  name=${dir##*/}; revision=$(git rev-parse HEAD) || return
  local -a engine=(podman) args=(build --tag "localhost/$name:local" --file "$dir/Containerfile")
  [[ $mode != rootful ]] || engine=(sudo podman)
  if [[ $name == noko-media-ffmpeg ]]; then
    mise run --quiet media:check-pins || return
    args+=(--build-arg "REVISION=$revision" --target media --timestamp 0)
    if [[ $mode == rootful ]]; then sudo env SOURCE_DATE_EPOCH=0 podman "${args[@]}" "$dir" || return
    else SOURCE_DATE_EPOCH=0 podman "${args[@]}" "$dir" || return; fi
  else
    # New Containerfiles must build offline; add an explicit pinned procedure if they require network.
    "${engine[@]}" "${args[@]}" --network=none "$dir" || return
  fi
  "${engine[@]}" image inspect --format 'IMAGE_ID={{.Id}}' "localhost/$name:local"
}
shopt -s nullglob
files=(containers/*/Containerfile)
if ((${#files[@]} == 0)); then echo 'No Containerfiles found' >&2; status=1; fi
for file in "${files[@]}"; do
  dir=${file%/*}; name=${dir##*/}
  run "build-rootful-$name" build_image rootful "$dir"
  run "build-rootless-$name" build_image rootless "$dir"
done
image=$(sed -n 's/^IMAGE_ID=//p' "$out/build-rootful-noko-media-ffmpeg.log" 2>/dev/null | tail -n 1)
if [[ $(tail -n 1 "$out/build-rootful-noko-media-ffmpeg.log" 2>/dev/null) != EXIT_STATUS=0 || ! $image =~ ^sha256:[[:xdigit:]]{64}$ ]]; then image=; fi
if [[ -n $image ]]; then
  run positive sudo podman run --rm --network=none "$image" /usr/bin/ffmpeg -version
else
  run positive false_reason 'No rootful image built successfully in this run'
fi
# The media image is scratch and contains neither a shell nor a network client.
# Reuse its pinned sources stage, where /usr/bin/curl is installed, for the egress probe.
build_probe_image() {
  sudo podman build --target sources --tag localhost/noko-egress-probe:local --file containers/noko-media-ffmpeg/Containerfile containers/noko-media-ffmpeg || return
  sudo podman image inspect --format 'IMAGE_ID={{.Id}}' localhost/noko-egress-probe:local
}
run build-egress-probe build_probe_image
probe_image=$(sed -n 's/^IMAGE_ID=//p' "$out/build-egress-probe.log" | tail -n 1)
if [[ $(tail -n 1 "$out/build-egress-probe.log") != EXIT_STATUS=0 || ! $probe_image =~ ^sha256:[[:xdigit:]]{64}$ ]]; then probe_image=; fi
run cargo-build mise exec -- cargo build --locked --offline --bin noko
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then run docker-info docker info; sed -i "/^EXIT_STATUS=/i Docker matrix row intentionally not exercised" "$out/docker-info.log"; status=1
else printf '%s\n' 'docker info' 'WAIVER: Docker daemon unavailable; Docker matrix row is not passed.' 'EXIT_STATUS=1' > "$out/docker-waiver.log"; status=1; fi
cli_case() (
  local label=$1 expected=$2 reason=$3 temp rc before after node
  if [[ $(tail -n 1 "$out/cargo-build.log") != EXIT_STATUS=0 ]]; then echo "SKIP: current guest binary build failed"; return 1; fi
  temp=$(mktemp -d /mnt/noko-build/containers-case.XXXXXX) || return 1
  trap 'rm -rf "$temp"' EXIT
  mkdir -p "$temp/home" "$temp/workspace" "$temp/state" "$temp/workflow"
  # The workflow and node files follow src/composition/execution/tests/inbound.rs.
  printf '%s\n' '{"id":"fixture","nodes":[{"id":"n","nodeFile":"node.json"}],"steps":[{"id":"s","nodeId":"n"}]}' > "$temp/workflow/workflow.json"
  if [[ $label == a ]]; then
    node='{"nodeType":"container","sandbox":{"backend":"container"},"container":{"runtime":"default","command":["/usr/bin/ffmpeg","-version"]}}'
    if find "$temp/home" "$temp/state" -mindepth 1 -print | grep -q .; then echo 'Default container absence check failed'; return 1; fi
    echo 'DEFAULT_CONTAINER_ABSENT: private HOME and NOKO_STATE_DIR are empty'
  else
    [[ -n $image ]] || { echo 'SKIP: no rootful image built in this run'; rm -rf "$temp"; return 1; }
    case $label in
      b) printf '#!/bin/sh\nif [ "$1" = image ] && [ "$2" = inspect ]; then printf "sha256:%%064d\\n" 0; exit 0; fi\nexec /usr/bin/podman "$@"\n' > "$temp/runner"; chmod 700 "$temp/runner"
         mkdir -p "$temp/home/.noko"
         printf '[media.tools]\ncontainer="media"\n' > "$temp/home/.noko/config.toml"; chmod 600 "$temp/home/.noko/config.toml"
         printf 'REGISTER_COMMAND=env HOME=%q NOKO_STATE_DIR=%q %q sandbox container register media --runtime podman --image %q --runner-path %q\n' "$temp/home" "$temp/state" "$CARGO_TARGET_DIR/debug/noko" "$image" "$temp/runner"
         env HOME="$temp/home" NOKO_STATE_DIR="$temp/state" XDG_CONFIG_HOME="$temp/home/.config" "$CARGO_TARGET_DIR/debug/noko" sandbox container register media --runtime podman --image "$image" --runner-path "$temp/runner" || return 1
         printf '%s\n' '{"id":"fixture","nodes":[{"id":"n","kind":"plugin","pluginId":"noko/audio-segments","version":"1","config":{"segmentSeconds":30}}],"steps":[{"id":"s","nodeId":"n"}]}' > "$temp/workflow/workflow.json"
         node='{}';;
      c) [[ -n $probe_image ]] || { echo 'SKIP: egress probe image unavailable'; return 1; }
         printf '#!/bin/sh\nif [ "$1" = info ]; then echo "{}"; exit 0; fi\nexec /usr/bin/podman "$@"\n' > "$temp/runner"; chmod 700 "$temp/runner"
         node=$(printf '{"nodeType":"container","sandbox":{"backend":"container","networkPolicy":"denied"},"container":{"runtime":"podman","image":"%s","runnerPath":"%s/runner","command":["/usr/bin/curl","--max-time","2","http://192.0.2.1/"]}}' "$probe_image" "$temp");;
      d) node=$(printf '{"nodeType":"container","sandbox":{"backend":"container"},"container":{"runtime":"podman","image":"%s","runnerPath":"/nonexistent/noko-podman","command":["/usr/bin/ffmpeg","-version"]}}' "$image");;
      e) echo 'SKIP: Linux CLI has no plugin projection policy; D24 projection is only wired in Apple admission tests'; rm -rf "$temp"; return 1;;
    esac
  fi
  printf '%s\n' "$node" > "$temp/workflow/node.json"
  snapshot() { python3 -I - "$temp/home" "$temp/workspace" <<'PY'
import hashlib, os, stat, sys
for root in sys.argv[1:]:
 for base, dirs, files in os.walk(root, followlinks=False):
  dirs.sort()
  for name in sorted(dirs + files):
   p = os.path.join(base, name); st = os.lstat(p)
   content = hashlib.sha256(open(p, 'rb').read()).hexdigest() if stat.S_ISREG(st.st_mode) else os.readlink(p) if stat.S_ISLNK(st.st_mode) else ''
   print(root, os.path.relpath(p, root), oct(st.st_mode), st.st_size, content)
PY
  }
  before=$(snapshot) || return 1
  printf 'CLI_COMMAND=env -u NOKO_DEFAULT_CONTAINER_RUNTIME -u NOKO_DEFAULT_CONTAINER_IMAGE -u NOKO_DEFAULT_CONTAINER_PROFILE XDG_CONFIG_HOME=%q HOME=%q NOKO_STATE_DIR=%q %q run %q --output json\n' "$temp/home/.config" "$temp/home" "$temp/state" "$CARGO_TARGET_DIR/debug/noko" "$temp/workflow"
  (cd "$temp/workspace" && env -u NOKO_DEFAULT_CONTAINER_RUNTIME -u NOKO_DEFAULT_CONTAINER_IMAGE -u NOKO_DEFAULT_CONTAINER_PROFILE XDG_CONFIG_HOME="$temp/home/.config" HOME="$temp/home" NOKO_STATE_DIR="$temp/state" "$CARGO_TARGET_DIR/debug/noko" run "$temp/workflow" --output json) > "$temp/cli.log" 2>&1
  rc=$?; cat "$temp/cli.log"; printf 'CASE_EXIT_STATUS=%s\n' "$rc"
  after=$(snapshot) || return 1
  if [[ $before != "$after" ]]; then echo 'Protected home or workspace changed'; rm -rf "$temp"; return 1; fi
  echo 'PROTECTED_TREES_UNCHANGED'
  if [[ $rc != "$expected" ]] || ! grep -Eiq "$reason" "$temp/cli.log"; then echo 'Expected status or case-specific reason missing'; rm -rf "$temp"; return 1; fi
  rm -rf "$temp"
)
run case-a cli_case a 125 'no default container is configured'
run case-b cli_case b 125 'local OCI image ID does not match the admitted digest'
run case-c cli_case c 125 'network.*(none|denied|isolat|verif|prov)'
run case-d cli_case d 125 'selected container runtime or runner is unavailable|selected OCI runner is not an owner-controlled executable' 
run case-e cli_case e 1 'no such file or directory|ENOENT'
exit "$status"
