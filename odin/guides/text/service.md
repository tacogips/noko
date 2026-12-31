# noko service

Discover the services of this build and issue short access keys for managed loopback hosts.

## Commands

```text
noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]
noko service serve --once --root DIR --profile inspect|reader
noko service key issue --keys DIR --instance I --generation G --scope S ... --ttl T --out FILE
noko service key inspect --keys DIR --id ID
noko service key revoke --keys DIR --id ID
noko service key list --keys DIR
```

## Examples

```sh
noko service discover --profile reader
noko service key inspect --keys "$KEYS" --id "$ID"
noko service key list --keys "$KEYS"
```

## Notes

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
