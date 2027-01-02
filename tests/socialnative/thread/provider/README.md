# Darwin Threads provider fixture

Run the ordinary fixture once from the coordinator with a verified absolute
Darwin driver built from this directory, pinned absolute Python, and a canonical
absolute OpenSSL executable. Use fresh canonical mode-0700 directories owned by
the current account for `CASE_DIR`, `CASE_HOME`, `CASE_TMP` and `WORK_ROOT`.
Use a trusted checkout for `REPO` and keep all executables and fixture sources
outside the fixture's writable tree. The coordinator verifies the driver and
tool identities before launch. Keep the launcher outside the social loopback
wrapper. Each child applies its own Seatbelt profile once.

```sh
(
    cd "$CASE_DIR" && umask 077 &&
    /usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C NO_COLOR=1 OTEL_SDK_DISABLED=true \
        "HOME=$CASE_HOME" "TMPDIR=$CASE_TMP" "TMP=$CASE_TMP" "TEMP=$CASE_TMP" \
        "XDG_CONFIG_HOME=$CASE_HOME/.config" "XDG_DATA_HOME=$CASE_HOME/.local/share" \
        "XDG_STATE_HOME=$CASE_HOME/.local/state" "XDG_CACHE_HOME=$CASE_HOME/.cache" \
        "$PYTHON" -IB "$REPO/tests/socialnative/thread/provider/peer.py" \
        "$DRIVER" --work-root "$WORK_ROOT" --openssl /usr/bin/openssl </dev/null
)
```

Each OpenSSL child has no network permission and can write only to certificate
storage. The listener binds IPv4 loopback on one ephemeral port and can write
only to its scratch directory. A dialing driver has outbound TCP permission at
that port alone. The five offline rows have no network permission and every
driver can write only to its own case directory. All children deny access to
the account's real `.noko`, both Keychain locations, and the six social-profile
Mach services. The launcher uses anonymous pipes to receive readiness and
acknowledge reaped drivers. Only the listener holds the listening socket and
loads the server keys. The launcher emits `Threads provider peer observed 21 cases`
after a clean listener exit and removal of its private tree.

Run synthetic controls separately with fresh private directories and the same
clean environment. In the command above, replace the Python script and its
arguments with the following and retain the stdin redirection.

```sh
"$PYTHON" -IB "$REPO/tests/socialnative/thread/provider/test_confinement.py" -v
```

Retain a complete foreground log, terminal status, tested revision, artifact
identity and exact invocation for each run. Preserve the original nested
Seatbelt failure log. Live external networking, real credentials, provider
sessions and a visible desktop are outside these runs. Stage A acceptance still
requires the existing tagged tests, mutation controls and integration evidence
specified in the connector boundary design.
