# Lima verification guest

Run `LIMA_HOME=/private/tmp/noko-linux.UwXVxa mise run p10:lima-provision -- --check` to inspect the guest. Provision with `NOKO_LIMA_PROVISION=1` and `--apply`; this stops and starts the instance. Repeating an apply first checks the configuration and stamp and is a no-op when they match. A changed Cargo.lock requires a new fetch.

The provisioner accepts `--lima-home` (required when called directly), `--instance`, `--worktree`, `--primary-git`, `--vemna`, `--build-dir`, `--cpus`, `--memory`, `--disk`, `--check`, `--apply`, and `--target-on-guest-disk`. Defaults are the current worktree, its common Git directory, the vemna path from trees.json when it is a real path, 4 CPUs, 8 GiB memory, 40 GiB disk and `$HOME/.builds/noko-lima/<instance>`. When trees.json contains `<VEMNA_ROOT>`, pass the actual absolute path explicitly with `--vemna /absolute/path/to/vemna`; pass it after `--` to the `p10:lima-provision`, `p10:linux-verify`, or `p10:containers` mise task. Disk is never shrunk. The guest target flag places build files under `~/noko-target` instead of the writable mount.

The mise task acquires `$LIMA_HOME/<instance>.noko-lock` using `guest-lock.sh`; other users of the guest must source it and call `lima_lock_acquire "$LIMA_HOME" "$instance" <slice-id>`. The lock stores PID, slice and UTC timestamp; dead PID locks are reclaimed. Direct calls to provision.sh require the caller to acquire the same lock. Do not manually remove an incomplete lock without checking the holder.

The current Debian image forbids 9p, so the provisioner retains a supported mount type (reverse-sshfs for this image). Mounts contain the worktree, common Git directory and vemna read-only, plus a writable build directory at `/mnt/noko-build`. Source `guest-env.sh` in the guest before building. Evidence and command logs belong in `target/IMPL-07/evidence/P10-C5-LIMA-PROV/`.

Lima may warn that the lock directory is not a valid instance because it resides directly in LIMA_HOME; this warning is harmless. A worktree revision change invalidates the stamp and triggers a full stop, setup and restart on the next apply.

Linux container nodes do not currently support projecting plugins into OCI containers. Nodes requiring plugins fail closed; plugin projection is supported on Apple platforms and Linux support is planned after 1.0.

Audit commands reading the checked-in tree pins require `--vemna-root /absolute/path/to/vemna` to replace `<VEMNA_ROOT>`; set `NOKO_AUDIT_VEMNA_ROOT` for the cutover task to pass this option.
