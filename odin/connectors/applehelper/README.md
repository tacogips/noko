# Noko Apple helper

The standalone macOS CLI discovers the headless Apple effects companion beside
its real executable. Build and install the companion from a trusted source
checkout with the system-selected Swift developer tools. The developer tools
must be installed under a root-owned path whose directories are writable only
by their owner. Command Line Tools under `/Library/Developer/CommandLineTools`
are one option.

The staging script uses the project's Python 3.13.18 from the operator
account's default mise installation
(`~/.local/share/mise/installs/python/3.13.18`). It locates that account's home
in the system account database and uses the interpreter directly in isolated
mode with site initialization disabled. Provision a private, trusted copy of the
pinned runtime at that location. Keep its executable, shared library and
standard library free of group or other write permission, even if the original
Python distribution shipped those modes.

Prepare a dedicated, owner-controlled standalone bin directory containing the
finished `noko` and its usual storage sibling. Use its absolute path with no
symlinks, traversal, or writable-by-others ancestors. Use a directory outside
app bundles and package manager installations. The host must already be signed
with the identifier `com.tacogips.noko`. A provisioned macOS signing identity
on the same Apple team must be available to the operator's signing tools.

```sh
sh odin/connectors/applehelper/stage.sh "$bin_dir" "$identity"
```

Success installs `NokoAppleNotifier.app` and prints the selected architecture
and a `helper_cdhash=<40 lowercase hex digits>` line. The installer seals the
bundle, verifies its signature and the host signature, and publishes the whole
bundle in one exclusive rename. An existing entry at the discovery name blocks
installation, including a dangling link. The installer leaves the host and
storage untouched. Run the installer on the architecture that will launch the
CLI, including when the CLI itself is universal.

Verify the reported pin independently before enrolling it. Inspect both
signatures with strict verification and the Apple generic anchor, check the
expected identifiers and matching teams, and confirm the sealed bundle and its
executable. Use the exact architecture reported by the installer when inspecting
the CDHash, for example:

```sh
/usr/bin/codesign --verify --strict --all-architectures \
  --test-requirement '=anchor apple generic and identifier "com.tacogips.noko"' "$bin_dir/noko"
/usr/bin/codesign --verify --strict --all-architectures \
  --test-requirement '=anchor apple generic and identifier "com.tacogips.noko-apple.notifier"' \
  "$bin_dir/NokoAppleNotifier.app"
/usr/bin/codesign --display --verbose=4 --arch "$arch" "$bin_dir/NokoAppleNotifier.app"
```

Installation grants no Apple authority. Provision the verified pin as
`helper_cdhash` in the owner's private version-1 effects policy with an
increased generation and only the grants presently authorized. System
permissions such as Automation, Accessibility and notifications are managed
separately. The host verifies the bundle and the suspended child, and the helper
checks its signed parent before reading its private pipes.

## Interruption, upgrade and rollback

After a failed or interrupted install, reopen the real bin directory and check
the exact discovery name before deciding how to continue. If it is absent,
rerun the original command. Each attempt uses fresh scratch, so abandoned
scratch does not block it. Only retire identified scratch after confirming all
its writers have stopped.

If the final entry exists or the script reports uncertainty, independently
verify the signature, signer, selected architecture, layout and pin against
the intended build before provisioning. Treat a missing success receipt as
uncertain. Leave a partially populated, unexpected or unverified entry in place
and prepare a fresh standalone directory. A hard interruption before the syncs
finish leaves durability unconfirmed.

For an upgrade, prepare and verify a new standalone directory with the desired
host pair and companion. Preserve the previous directory. Quiesce users, select
the explicit new CLI path and provision its verified pin with another increased
policy generation. For rollback, switch back to the preserved host pair and
verified companion and enroll its pin with a fresh higher generation under
current authorization. Use current grants and do not replay interrupted effects.
To withdraw a first installation, remove its authority before retiring the
dedicated directory.
