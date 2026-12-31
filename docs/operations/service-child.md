# Maintain the macOS service child

See [Run a shared service child on macOS](../../odin/guides/text/service.md#run-a-shared-service-child-on-macos)
for installation, digest approval, catalog updates, invocation and receipts.

## Build the native list helper

From the repository root, build the helper separately from
[reviewed source](../../odin/cmd/noko-service-list/main.c) on the target
architecture. Verify the executable's SHA-256 against the independently
approved digest before installing its exact bytes.

```sh
cc -std=c11 -O2 -Wall -Wextra -Wl,-adhoc_codesign \
  odin/cmd/noko-service-list/main.c -o /path/to/noko-service-list
```

## Qualify a Darwin build and architecture

The Darwin list helper is limited to native arm64 on build `26A425`.
Inspection, locked admission and profile rendering check the build and
architecture. Other hosts can inspect the binding, but cannot invoke
the helper. A new OS build requires its own qualification.

Record `/usr/bin/sw_vers -buildVersion` and `/usr/bin/uname -m` on each
native validation host. Review the kernel's enumeration interfaces for that
exact build and ABI, including legacy interfaces such as
`getdirentriesattr`. A successful launch alone does not qualify a host.

Use an isolated candidate build with only the candidate pair provisionally
listed in [the reviewed host table](../../odin/cmd/noko/service_child_profile_darwin.odin).
Build the CLI and host tests with the pinned Odin compiler, then run the
[offline driver](../../tests/catalogparity/service_child.py) in a private
scratch directory.

```sh
. scripts/check-modes.sh
work="$PWD/.raven/dyld-validation"
mkdir -p "$work"
odin build odin/cmd/noko $check_plain -vet -vet-nil-deref -vet-uninitialized \
  -vet-atomic-access -out:"$work/noko"
odin build odin/cmd/noko -build-mode:test $check_plain -vet -vet-nil-deref \
  -vet-uninitialized -vet-atomic-access -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
  -define:ODIN_TEST_THREADS=1 -out:"$work/host-tests"
"$work/host-tests" -tests:service_child_profile_uses_literal_rules
TMPDIR="$work" python3 -B tests/catalogparity/service_child.py \
  "$work/noko" "$work/host-tests"
```

On a native build or architecture outside the reviewed set, run the driver
with `--unsupported` using binaries for that architecture. The driver
requires unavailable, preserves denial and stale-selection precedence,
and observes zero wrapper starts and helper entries. For a candidate pair,
the default driver requires the original shipped list, rejected-profile
entry counts, and exact status items from the separate, digest-pinned
directory probe. It also runs the identical probe bytes with `--fixed`,
empty environment and EOF under the unconfined test harness. Require a
successful root open. The controls for
`getdirentries`, `getdirentries64`, `getattrlistbulk` and ordinary
directory iteration must each return at least one entry. The additional
legacy `getdirentriesattr` control on this build and volume must return
`ENOTSUP` outside the profile. Inside the profile, every enumeration
probe, including the legacy call, must return a permission error.
An unsupported operation never counts as a denial. The profile also
denies `searchfs`. An incomplete control or uncovered ABI operation
leaves the pair unqualified. Keep the commands, complete logs, exit
statuses and reviewed commit with the qualification evidence.
