# Private managed launch frame v1

The foreground OfflineRun is the trusted launcher. It owns a new private run
and its exclusive flock from creation through physical shutdown. The caller
must exclude other writers and unmanaged starts for the entire run. A local
socket, matching UID or executable path alone conveys no approval. Path-based
exec relies on continuous custody of the installed name and the retained
original file. A runtime that cannot establish that continuity must refuse.

## Foreground controls

`{"launch":{"expect":"STATE","transaction":"TX","current":"PIN"}}` selects the
exact canonical state, surviving committed receipt transaction and Current pin.
State includes the root, sequence and Previous pin, including explicit absence.
The selection must match the owner's retained successful authorized apply or
reconciled recovery. A read-only status report never creates approval. A
successful reviewed recovery must match the original retained transition and
fresh status must independently name the surviving receipt, which can differ
from the recovery request ID. All selection fields use canonical lowercase
delivery text. Duplicate JSON fields are refused.

Launch runs synchronously. While it owns a product it refuses overlapping
delivery commands, build configuration and workspace writes. SIGINT and
SIGTERM delivered to the foreground launcher request drain. An embedding
owner can call `request_stop()`. Each launch uses a fresh channel and nonce.
Install, rollback and uninstall still use the existing reviewed installer
commands and write grants.

A joined reply requires a bound terminal acknowledgement, channel EOF,
direct child exit zero, an empty product process group, a released profile
app lock, current named pins and a matching fresh native status after physical
join. Attachment is fenced even when the attached process exits zero.
`not-stopped` retains custody and the pinned descriptors. `fenced` and
`attached` need independent reconciliation before any new launch or write.
`refused` before exec on a failed physical observation latches idle drift.
Ending the foreground owner waits for the owned process group before closing
the lease. No process in that group is signaled by PID or group ID through this
protocol.

`{"reconcile":{"expect":"STATE","transaction":"TX","current":"PIN","incumbent_released":true}}`
requires an independent reviewed clean result and independent confirmation
that any incumbent left. Empty values for Current or transaction correspond to
the canonical selected receipt. The owner requires physical join, checks the
profile app lock without creating it and compares native status to retained
history. For a lost installer result with a clean committed successor it also
requires the native recovery acknowledgement of that exact transaction. A
journal still present requires the existing reviewed native recovery path.
A clean idle owner has nothing to reconcile. Reconciliation clears custody
for another operation. Old channels, pins and nonces cannot resume.

## Process and descriptors

The sole exec target is the absolute canonical
`install/Noko.app/Contents/MacOS/noko-app` under the run. The argv vector has
exactly one word, the target. The child starts in the pinned `scratch`
directory and its only environment entries are the following.

| Variables | Values |
| --- | --- |
| `HOME` | Absolute run `home` |
| `TMPDIR`, `TMP`, `TEMP` | Absolute run `scratch` |
| `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME`, `XDG_CACHE_HOME` | Absolute run `config`, `data`, `state`, `cache` respectively |
| `PATH`, `LC_ALL` | Empty and `C` respectively |

| FD | Source and binding |
| --- | --- |
| 0, 1, 2 | `/dev/null` |
| 3 | Pinned euid-owned 0700 workspace, directly named `workspace` under FD 6 |
| 4 | Pinned euid-owned 0700 install parent, directly named `install` under FD 6 |
| 5 | Child endpoint of a private connected AF_UNIX stream socketpair created by the launcher |
| 6 | Pinned euid-owned 0700 run root and inherited open description of the exclusive flock |

Spawn uses Darwin CLOEXEC_DEFAULT, explicit mappings and a new process group
whose ID is the spawned PID. There are no other inherited descriptors.
The receiver must immediately set CLOEXEC on 3–6, preserve those descriptors
through its physical supervisor join, and exclude them from all descendants.
FD 5 is reserved for the launch channel. Its presence or ambiguous managed
shape must participate in managed classification before HOME effects. No
environment flag bypasses the check. No control is provided on stdout, stderr,
argv, a profile receipt or any filesystem side channel.

Resolve and inspect the kernel's name and independently rewalk the canonical
roots using no-follow directory opens. Ancestors of the run may cross a mount.
The run, its pinned private directories and its installed objects share the
run device. Compare root IDs both on held descriptors and by the expected
names. Compare `HOME` to the named `home` object and owner frame. Use a fresh
open description of `.` relative to FD 6 for the nonblocking flock contention
test. Contention is evidence only under the trusted foreground owner
assumption. Reject read, identity, path, lease or cleanup errors. Paths fit in
Darwin's 1024-byte path buffer including the NUL.

On FD 5 in the child use `getsockopt(0, LOCAL_PEERPID=2)` with an exact PID
result, and `getpeereid`. The socketpair captures the creator's credentials
at creation. Require the peer to match the live parent, the frame's parent
PID/birth and the current euid. Both processes independently query the
spawned child's PID/birth. For the parent, the child's actual kernel
parent, process group, uid and executable path must match the launch.
The parent checks the spawned process directly because the socketpair peer
credentials were captured at creation. PID values are 2 through INT32_MAX.
Birth is `pbi_start_tvsec * 1000000 + pbi_start_tvusec` from exact
`PROC_PIDTBSDINFO` for that PID. Seconds must be positive, microseconds below
1,000,000 and the result must fit in u64. Both processes' observations depend
on the same exclusive custody of the executable name.

The managed app and its local CLI and storage subprocesses must stay in the
product group until joined. The ack asserts completion of the real service
drain and physical joins. Outside observers verify direct reap and group
absence with a signal-zero probe, and check the application's real profile
lock. An app declaration cannot replace those observations. Attachment
requires independent incumbent release even after the attached process and
its group are gone. Never hand an attached process job authority.

## Stream records

Use packed big-endian values. Each frame has the 11-byte header below,
followed immediately by exactly the specified body. Numeric fields have
no padding. Limits apply before storage or reads based on a length.

| Field | Bytes |
| --- | ---: |
| Literal ASCII `NOKOLCH1` | 8 |
| Type | 1 |
| Payload length, u16 | 2 |

The largest payload is 593 bytes and the largest frame is 604 bytes. Decode
only messages allowed by the current phase and direction. Unknown types,
lengths, partial frames, premature EOF, replay, unexpected bytes between
startup frames and bytes after a terminal frame are failures. A stream may
deliver short reads/writes. Poll with the remaining raw monotonic deadline,
retry EINTR and would-block without resetting it, and use SO_NOSIGPIPE.
The owner polls in intervals of at most 100 ms. Zero, regressing, overflowing
or failed clock observations refuse. Startup uses
`CLOCK_MONOTONIC_RAW` nanoseconds, with a deadline set immediately before exec,
at most 5,000,000,000 ns ahead. It must still be strictly in the future at
each startup cut including completion and observation of Ack. The frame
deadline never becomes a delivery or job deadline. A stop or terminal
exchange allows at most 3,000,000,000 ns for clean physical shutdown.
Expiration latches a fence and retains custody if join is still unconfirmed.

### Launch (type 1, parent to child)

The fields are ordered as follows.

| Field | Bytes |
| --- | ---: |
| Caller ID, run ID, fresh launch nonce, committed receipt transaction, each nonzero | 4 × 16 |
| IDs of run, workspace, install and home in that order | 4 × 16 |
| Euid, parent PID, spawned PID, each u32 | 12 |
| Parent birth, child birth, startup deadline, each u64 | 24 |
| Canonical state length, u16 | 2 |
| Exact binary canonical state | 99 or 147 |
| IDs of Current `Noko.app`, `Contents`, `MacOS` in that order | 3 × 16 |
| Stable role observations followed by SHA-256, app then CLI | 2 × (84 + 32) |

Each ID is a u64 Darwin device value zero-extended from u32 and a u64 inode.
Both components must be nonzero. The canonical state is
`desktopdelivery.decode_state` input. Require an occupied Current, exact
Previous presence, nonzero sequence, install root equality and complete
consumption. The state includes both full bundle pins.

Each stable role observation contains ID (16 bytes), size (u64), mode with
file type, uid, gid, link count, BSD flags and file generation (six u32s in
that order), then modification, change and birth times (each signed i64
seconds and u32 nanoseconds, in that order). The digest immediately follows.
Access time is excluded. Each role must be an euid-owned, single-link regular
0755 file on the install device with no flags or ACL, 1 through 512 MiB.
The directory walk uses euid-owned 0755 directories on that device. The
parent holds both exact original descriptors opened before exec and checks
the descriptor and the name against their frozen observations. The app must
independently match and retain the original app and CLI descriptions before
entering election or handing out any authority.

The parent brackets the pin capture with clean, successful native status
under the same run lease and verifies the original role sizes and SHA-256
against the ordered Current stage sidecar. The sidecar stays in
`workspace/stage-<generation>/bundle.record`. The parent bounds its read to
256 KiB and matches the full record digest. Native status inspects both
occupied slots, enforces full directory and metadata custody and verifies
the installer receipt, fixed inventory, release and close outcomes.
The app must use its own read-only native status adapter during product
custody. It must compare the full state, receipt, tree, ordered member
evidence and original role observations before election. The inventory still
has the five fixed leaves including storage, icon and plist. Existing
worker-side CLI selection and seal checks still apply. Do not derive
authority from a partial manifest match or an installer preview.

### Challenge, Ack and terminal messages

Let **binding** be the 16-byte launch nonce followed by SHA-256 of the
complete Launch frame including the 11-byte header. The child creates one
fresh nonzero 32-byte challenge after validating Launch. The parent creates
one fresh nonzero 32-byte reply token after validating Challenge. The reply
token binds terminal messages to this acknowledged handshake and cannot be
predicted by a frame queued before Ack.

| Type | Direction | Exact payload |
| --- | --- | --- |
| 2 Challenge | Child to parent | Binding (48), challenge (32) |
| 3 Ack | Parent to child | Exact Challenge payload (80), reply token (32) |
| 4 Stop | Parent to child | Binding (48), reply token (32) |
| 5 Joined | Child to parent | Binding (48), reply token (32) |
| 6 Attached | Child to parent | Binding (48), reply token (32) |

Verify peer, pinned roots and images, raw deadline, exact child identity and
live retained channel before Challenge/Ack. The child must refuse on missing
or partial Ack. A successful Ack only admits the managed startup checks and
does not confer election, job consent or worker permission.

Keep FD 5 live after Ack. Any loss, tail, drift or shutdown ambiguity latches
a veto on new work. Stop asks the app to revoke admission and drain on its
existing stop paths. Joined is emitted once, only after actual clean drain
and safe release of the app owner, then the child closes its endpoint and
exits. Attached is emitted once for acknowledged attachment and is also
followed by EOF and exit. It never releases the incumbent. A sent frame can
be observed after loss. Existing job and installer indeterminate outcomes
remain separate.

## Coordinator launcher regressions

On Darwin arm64, use a private 0700 scratch directory on the configured build
volume. The coordinator can generate and compile the peer, then exercise the
foreground owner from the checkout root.

```sh
python3 -B tests/desktop_delivery/managed/launcher_peer.py > "$scratch/launcher-peer.c"
clang -arch arm64 "$scratch/launcher-peer.c" -o "$scratch/launcher-peer"
python3 -B tests/desktop_delivery/managed/launcher_controls.py \
  --peer "$scratch/launcher-peer" --build-root "$scratch"
```

The regression peer uses the actual process, socket, lease and descriptor
paths. Its synthetic delivery subprocess permits controlled receipt and
transport observations. Run the existing native command status-only, full
delivery and recovery consumers against the unchanged command gates too.
The synthetic peer exercises launcher ownership. Actual app classification,
election, job admission, worker handoff, current replay and complete offline
acceptance still require the subsequent native integration.
