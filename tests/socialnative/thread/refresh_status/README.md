# Darwin Threads refresh status probes

These eight synthetic responses exercise the public `threads.provider_refresh`
callback through the ordinary no-define Darwin driver and real loopback TLS.
Run the sealed [21-row provider fixture and its 12 confinement controls](../provider/README.md)
separately with the original sources and executable. Keep the tagged
`connector_thread.provider_open_preserves_authority` check separate as well.

| Probe | Wire response | Expected refresh result |
| --- | --- | --- |
| `completed-401` | 401 with a complete opaque body distinct from row 19 | Rejected |
| `completed-204` | 204 with no body or Content-Length | Failed |
| `completed-302` | 302 with a same-origin Location | Failed |
| `completed-400` | Complete 400 | Failed |
| `completed-403` | Complete 403 | Failed |
| `completed-429` | Complete 429 with Retry-After 0 | Failed |
| `completed-503` | Complete 503 with Retry-After 0 | Failed |
| `truncated-503` | Same headers and advertised length as the complete 503, then all but the last body byte and connection close | Rejected |

Every driver checks the full `auth.Refreshed{expires_at = 23}` sentinel and
observes exactly one opener call, zero resolutions, one dial and one admitted
write. The listener checks one accept, one handshake with the expected SNI
and one exact GET with the expected target, authority and framing. A retry or
redirect with an extra dial or write fails those checks. The listener sends
each response on a connection that closes after that response. It drains
after every child and again before final cleanup.

## Coordinator invocation

Use the pinned absolute `PYTHON` and `ODIN`, absolute `REPO` at the checked
revision, and the existing pinned compiler dependencies prepared offline.
Use fresh canonical private mode-0700 directories for `STAGE`, the build
environment's `BUILD_HOME` and `BUILD_TMP`, and the launch environment's
`CASE_DIR`, `CASE_HOME`, `CASE_TMP` and empty `WORK_ROOT`. Keep `STAGE`,
`DRIVER`, the toolchain and sources outside the fixture's writable roots.
Put the generated executable `DRIVER` at an absolute path under the
coordinator's private verification artifact root. Use the existing clean
offline build environment and compiler identity checks.

From the repository root, stage the derived fixture, check it and link the
ordinary executable in the coordinator's build slot.

```sh
"$PYTHON" -IB "$REPO/tests/socialnative/thread/refresh_status/prepare.py" "$STAGE"

/usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C NO_COLOR=1 \
    "HOME=$BUILD_HOME" "TMPDIR=$BUILD_TMP" "TMP=$BUILD_TMP" "TEMP=$BUILD_TMP" \
    "$ODIN" check "$STAGE" -o:none -debug -vet -vet-nil-deref -vet-uninitialized \
    -vet-atomic-access -custom-attribute:raven_checked,raven_wrap \
    "-collection:refresh_probe=$REPO/odin"

/usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C NO_COLOR=1 \
    "HOME=$BUILD_HOME" "TMPDIR=$BUILD_TMP" "TMP=$BUILD_TMP" "TEMP=$BUILD_TMP" \
    "$ODIN" build "$STAGE" -o:none -debug -vet -vet-nil-deref -vet-uninitialized \
    -vet-atomic-access -custom-attribute:raven_checked,raven_wrap \
    "-collection:refresh_probe=$REPO/odin" "-out:$DRIVER"
```

Require each command to exit zero before proceeding. The preparer verifies
four frozen source hashes and requires an empty stage. It copies the listener
and confinement policy byte for byte and derives the response sequence and
driver assertions from the other two sources. Retain its four output hashes
and verify the staged inputs and executable before launch. The launcher
checks input identities again before every spawn.

Run the launcher in the foreground outside any enclosing Seatbelt wrapper.
It uses the existing three child roles. OpenSSL is offline. The listener has
loopback TLS permission. Each driver has outbound TCP only to the listener's
one port. Each role has its original write boundary, real-account and
Keychain denials, and Mach-service denials.

```sh
(
    cd "$CASE_DIR" && umask 077 &&
    /usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C NO_COLOR=1 OTEL_SDK_DISABLED=true \
        "HOME=$CASE_HOME" "TMPDIR=$CASE_TMP" "TMP=$CASE_TMP" "TEMP=$CASE_TMP" \
        "XDG_CONFIG_HOME=$CASE_HOME/.config" "XDG_DATA_HOME=$CASE_HOME/.local/share" \
        "XDG_STATE_HOME=$CASE_HOME/.local/state" "XDG_CACHE_HOME=$CASE_HOME/.cache" \
        "$PYTHON" -IB "$STAGE/peer.py" "$DRIVER" --work-root "$WORK_ROOT" \
        --openssl /usr/bin/openssl </dev/null
)
```

Require zero exit, empty stderr and an empty `WORK_ROOT`. Stdout must have
one `<probe>: wire passed; passed` line per row in table order, followed by
`Threads refresh status peer observed 8 cases`. A recognized assertion
failure allows the listener to finish checking the wire. After clean
listener exit and cleanup, the launcher reports the row and whether its
result, sentinel or both differed, and exits 1 without the success line.
All other child failures use the existing bounded role and exit diagnostics.

## Negative controls

Use one separately staged source copy and freshly built executables per
mutant, with fresh private roots for each launch. Keep the vendor pins,
fixture, preparation hashes, compiler options and all other inputs fixed.
Make only the indicated edit in the staged copy of
`odin/connectors/thread/provider_darwin.odin`, inside `provider_refresh`
after response cleanup is registered. Build using that copy as `REPO`.
Use the original fixture invocation for row 19 and row 21 against the ordinary
driver built from the same mutated copy. Require all builds to succeed and
the harness to reach the indicated assertion. A startup or infrastructure
failure does not kill a mutant.

| Mutant | Staged edit | Required negative evidence |
| --- | --- | --- |
| Old guard | Replace the error branch and status switch with `if failure.code != .None \|\| reply.status != 200 {return .Failed if failure.delivery == .Not_Sent else .Rejected}` | Sealed row 19 `rejected` fails. Additional `completed-401` reports `wire passed; result mismatch`. |
| Reject all completed non-200 | Change only the status switch default from `.Failed` to `.Rejected`. | All six expected-Failed additional rows report `wire passed; result mismatch`. |
| Fail every transport fault | Replace the error branch's delivery expression with `return .Failed`. | Sealed row 21 `dropped` fails. Additional `truncated-503` reports `wire passed; result mismatch` and `completed-503` passes. |
| Publish on failure | In the completed-401 branch set `result.expires_at = 0` before returning `.Rejected`. | Additional `completed-401` reports `wire passed; output sentinel mismatch`. |

Each mutant's additional fixture must exit 1, have a clean work root and
produce the specified mismatches only. Preserve the original failing evidence.
For every preparation, check, build and launch retain the revision, mutant
diff where applicable, exact invocation, input and executable identities,
terminal exit status and complete log path. Keep only sanitized diagnostics
and artifact metadata. Never retain bodies, targets, headers, certificate
keys or secrets in logs. A timeout or incomplete log leaves the check open.
The remaining acceptance obligations in
[the reviewed design](../../../../docs/migration/threads-refresh-result.md#coordinator-acceptance-remains-open)
still apply.
