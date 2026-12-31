# noko service

Discover the services and connector effects of this build and issue short access keys for managed loopback hosts.

## Commands

```text
noko service --help --effects
noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]
noko service effects --profile inspect|reader [--scope discover|read ...] [--id ID]
noko service serve --once --root DIR --profile inspect|reader
noko service serve --once --root DIR --profile inspect|reader --effects
noko service key issue --keys DIR --instance I --generation G --scope S ... --ttl T --out FILE
noko service key inspect --keys DIR --id ID
noko service key revoke --keys DIR --id ID
noko service key list --keys DIR
```

## Examples

```sh
noko service discover --profile reader
noko service effects --profile inspect --id web.rest_write
noko service effects --profile reader --scope discover --id web.fetch
noko service key inspect --keys "$KEYS" --id "$ID"
noko service key list --keys "$KEYS"
```

## Notes

`effects` compares shipped CLI routes. It returns one JSON object with rows in ID order.
`inspect` lists public Web descriptions and deferred marketing status. `reader` also lists
the document and PDF routes. Repeated `--scope` options narrow visibility. A list containing
only `read` returns no rows because visibility requires `discover`. An exact hidden ID is
refused as denied. An absent ID is refused as unknown.

Each row lists the CLI forms, inputs, outputs, effects, required grants, platform, bounds and
any local persistence. `routeSupported` describes a shipped route on this platform.
`serviceInvocation` is always false. Reading a description never lends a private directory,
authorizes public network access, signs in, approves a mutation or permits model input.
For example `web.rest_write` displays POST, PUT and PATCH as separate operations and reports
`separate_approval_required` for each.

On Darwin, `serve --effects` checks that the absolute root is user-owned and group and
other users lack write access. It serves the same comparison to one authenticated IPv4 loopback request. This mode needs no service
index or installed connector. Pass 64 fresh lowercase hex digits and a newline on stdin,
then close stdin. Keep the bearer private. POST JSON to the announced URL with the exact
Host, the same HTTP Origin if supplied, and the bearer in the Authorization header.
The listener lasts five seconds. The only query root in this mode is `connectorEffects`.
A request body can contain
`{"query":"{connectorEffects(id:\"web.rest_write\"){rows{id operations{id effect reason}}}}"}`.
The original `serve` syntax uses `serviceManifest`.

`key issue` writes a secret token to FILE: keep it private and never print it. `revoke` is final.
`key list` reads a private initialized DIR and returns a JSON array of up to 4096 grants sorted by public ID.
It reports pending, active, expired and revoked records without tokens or digests. It records the observed time in DIR.
The reported state describes the record. Serving still requires a current grant.

See `noko service key --help`. Exit 0 success, 1 refused or failed, 2 usage.

## Run a shared service child on macOS

```sh
noko service child inspect --root "$ROOT" --profile reader --id shared/command/list
noko service child invoke --root "$ROOT" --profile reader --id shared/command/list \
  --selection "$SELECTION" --authorize-read
```

`inspect` reads the catalog. Use the selection from a response with
`"available":true`. The selection binds the profile, directory identity,
parents, catalog revision and exact approved helper bytes. Invoke requires
the reader ceiling and explicit read authorization on every call. Use
`noko service child --help` for syntax. The service catalog continues to
advertise external rows as declarations, including this child.

Use a trusted native `noko-service-list` for your Mac's architecture. The
maintainer can build it separately from reviewed source.

```sh
cc -std=c11 -O2 -Wall -Wextra -Wl,-adhoc_codesign \
  odin/cmd/noko-service-list/main.c -o /path/to/noko-service-list
```

Obtain the expected SHA-256 from the trusted distribution or separately
review and verify the build. Verify the executable against that digest
before copying the exact bytes to `bin/list` in the shared package.
Provision the expected digest as 64 lowercase hex characters and one
newline in `$HOME/.noko/service/list.sha256` with mode 0600. The file
must be regular, have one link and belong to the local owner. Keep
`$HOME/.noko` and its `service` directory owner-only, with no symlinks
in the path. Keep the authoring root disjoint from the private service
directory. A missing approval disables execution.

Serialize replacement or withdrawal with an exclusive BSD `flock(2)` on
the open `$HOME/.noko/service` directory. Keep that directory inode in
place. While holding the lock, replace the digest by renaming a new
mode-0600 file over it, or withdraw approval by removing the digest file.
This lock orders changes against final launch admission. A helper admitted
before withdrawal can finish. Catalog pins alone establish catalog
identity. To switch helpers, update the child's pin and each affected
package ancestor's pin, install the independently verified digest under
the lock, then inspect again. The mutable local parent's origin changes
with the child as well.

Both roots must directly reference the shared package's version 1.0.0
command `list`. Its contract is `list_request` to `list_result`, with
scope `read`, fixed argument `--fixed`, a 120-second timeout and one
repeatable valueless `verbose` flag descriptor. Invocation sends no optional
flags and gives the helper EOF on stdin. Seatbelt confines the private
copy to its fixed read operation.

Darwin support is specific to a native macOS build and architecture pair.
The list helper reads its compiled operation names. The Seatbelt profile gives
dyld read-only access to the literal root directory for relative opens and
explicitly denies the three directory-enumeration syscalls. Each descendant
still requires its own authorization. An independently verified helper digest
is required even on a qualified host.

A successful receipt includes the selection, both parent origins, the
child and entry digests, the handler version and the checked result.
`result_sha256` hashes the compact JSON result object, without a trailing
newline. Save the receipt if you need it later. The result has at most 64
distinct sorted ASCII operation names. `stale_selection` means the
binding changed. Inspect again after checking the catalog. `denied` means
read authorization or owner approval is missing or invalid.
`unavailable` means this platform or row lacks the binding. `unknown`
means the CLI could not establish a successful result after a possible
start. There is no automatic retry. `cleanup` reports a failure releasing
the private staging material.

### Maintainer validation for the Darwin list helper

The Darwin list helper is limited to native arm64 on build `26A425`.
Inspection, locked admission and profile rendering check the build and
architecture. Other hosts can inspect the binding, but cannot invoke
the helper. A new OS build requires its own qualification.

Record `/usr/bin/sw_vers -buildVersion` and `/usr/bin/uname -m` on each
native validation host. Review the kernel's enumeration interfaces for that
exact build and ABI, including legacy interfaces such as
`getdirentriesattr`. A successful launch alone does not qualify a host.

Use an isolated candidate build with only
the candidate pair provisionally listed. Build the CLI and host tests with
the pinned Odin compiler, then run the offline driver in a private scratch
directory.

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
empty environment and EOF under the unconfined test harness. Require a successful root open. The controls for
`getdirentries`, `getdirentries64`, `getattrlistbulk` and ordinary
directory iteration must each return at least one entry. The additional
legacy `getdirentriesattr` control on this build and volume must return
`ENOTSUP` outside the profile. Inside the profile, every enumeration
probe, including the legacy call, must return a permission error.
An unsupported operation never counts as a denial. The profile also
denies `searchfs`. An incomplete control or uncovered ABI operation
leaves the pair unqualified. Keep the commands, complete logs, exit
statuses and reviewed commit with the qualification evidence.
