# Local Apple media tools

This backend uses an Apple silicon Mac, a locally installed Containerization helper, and a provisioned native arm64 Linux guest. The usual Noko CLI build has no Swift dependency. An operator selects a media grant, an Apple container registry profile, and the local backend explicitly.

Use a root-owned installation prefix with no links, aliases or writable ACLs. All directories and payloads below the prefix must be writable only by root. Use these paths relative to the prefix.

| Path | Content |
| --- | --- |
| `libexec/container` | Independently trusted Apple Container CLI 1.8.0 release at commit `762220b`. Apple's normal install uses `libexec/container` for a directory, so provision the reviewed executable at this path under the dedicated prefix. |
| `libexec/noko-media-apple` | Native helper linked to Containerization 0.60.1 revision `a483ade31353f8c61f7ce68582cc51a0f1b06c5b`, signed with hardened runtime and the included virtualization entitlement. |
| `share/noko-media/kernel` | Compatible arm64 Linux kernel with cgroup v2, ext4 and virtiofs support. |
| `share/noko-media/init.ext4` | Read-only ext4 initial filesystem for the matching offline vminitd. |
| `share/noko-media/root-<64hex>.ext4` | Final read-only ext4 filesystem for the workload. |

Build the disks offline with clean, journal-free ext4 filesystems. Provide an empty `/input/media` directory in the workload disk, `/usr/bin/ffmpeg`, `/usr/bin/ffprobe`, their required codecs and libraries, and the linked `/usr/bin/noko-media-measure`. Compute the SHA-256 of the complete final workload disk and name it with those 64 lowercase hex digits. Register that digest as the selected profile’s image ID using `sha256:<64hex>`. The digest identifies the ext4 file bytes. OCI references and mutable image names are rejected. Recompute the helper digest after signing.

The local configuration uses the following fields. Replace the example paths, profile name and pin placeholders with the provisioned values.

```toml
[media.tools]
profile = "offline-media"

[sandbox.apple_container]
enabled = true
cli_path = "/opt/noko-media-local/libexec/container"
allowed_versions = ["1.8.0"]

[media.apple_local]
enabled = true
cli_sha256 = "<64 lowercase hex digits>"
helper_sha256 = "<64 lowercase hex digits>"
kernel_sha256 = "<64 lowercase hex digits>"
init_sha256 = "<64 lowercase hex digits>"
```

Keep the existing grant and staged input configuration. Generic Apple Container registry resolution stays closed. The native media port uses the pinned CLI only to query its version. It verifies the private disk copies and uses the linked helper directly for guest execution. It treats a missing file, changed binding, bad signature, unsupported platform, absent virtualization support, or failed measurement as refusal. The guest has no network interface except loopback and has no host output mount.

The offline link check uses the preprovisioned SwiftPM repositories at `.raven/media-swiftpm-repositories`. Set `NOKO_MEDIA_SWIFTPM_REPOSITORIES` to select another provisioned repository cache. The helper build needs the local Xcode SDK and codesign. A single outer sandbox denies network access for SwiftPM and its children. If `NOKO_MEDIA_LINUX_SYSROOT` is set, the guest probe links against that arm64 Linux sysroot with Clang and LLD. Otherwise the installed Zig toolchain links a static arm64 Linux musl executable. Both builds use private scratch, caches and HOME. Missing inputs leave the corresponding link gate open. The check does not launch a guest.

Recovery uses private `~/.noko/media-apple` attempts. A locked attempt belongs to an active invocation. An unlocked attempt with uncertain custody blocks subsequent invocations. Preserve it for independent reconciliation of the corresponding VM and files. PID disappearance and age do not authorize removal.
