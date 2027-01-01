# Loopback TLS fixture

Isolated Python TLS peer and certificate scenarios for the provider transport
tests (design: `docs/migration/noko-provider-transport.md`, "Required
evidence", loopback paragraph). It is a test peer only: it contains no Odin
caller, no production code and no provider data.

Files: `pki.py` (throwaway CAs and leaves through the OS `openssl`),
`fixture.py` (peer, observations, command line), `selfcheck.py` (client side
assertions of every scenario). Python standard library only.

## Safety rules the code enforces

* Binds the literal `127.0.0.1`, port chosen by the caller (`0` lets the OS
  assign one; read `fixture.port`). Peers that are not loopback are refused.
* Only synthetic names under `.test`: `api.fixture.test` (valid),
  `wrong.fixture.test` (wrong SAN) and `redirect.fixture.test` (redirect
  target). Nothing is resolved; the caller maps them to the fixture itself.
* Trust: the only anchor ever offered is `<dir>/pki/ca.pem`, meant for the
  harness trust object. `other-ca.pem` is for controls only. Nothing is
  installed, no store is edited, validation is never disabled.
* Private keys stay `0600` in a `0700` directory. Request payload is never
  printed or stored; only length, SHA-256, and the synthetic Host/Origin values.
* Bounded: at most 4 served connections. More are accepted, counted and closed
  at once: the first 2 keep a detail record, `omitted` counts the rest,
  16 KiB head, 4 MiB body, 120 s maximum lifetime, every wait sliced at 20 ms.
  `stop()` joins every thread, force closes and re-joins stragglers, and records
  `thread_leak` / `thread_forced` as an observation error.
* Fail closed: an internal fault, a thread leak or reading evidence before
  `stop()` raises `ObservationError`; a run with errors is a failed run.

## Scenarios (`SCENARIOS` in `fixture.py`)

| name | leaf | peer behaviour | client must observe |
| --- | --- | --- | --- |
| `ok_stream` | good | reads POST, streams chunked reply with gaps, `close_notify` | success, streamed chunks, clean EOF |
| `wrong_san` | SAN `wrong.fixture.test`, CN right | would stream if it ever handshook | certificate name failure, zero app bytes |
| `expired` | validity ended | same | expiry failure, zero app bytes |
| `unknown_ca` | signed by an untrusted CA | same | issuer failure, zero app bytes |
| `handshake_stall` | good | reads ClientHello, never answers (reply withheld in a memory TLS engine) | handshake timeout, zero app bytes |
| `blocked_upload` | good | reads head only, never drains body (small receive buffer) | upload blocks |
| `delayed_head` | good | request read, response head after `delay_s` | head timeout |
| `metadata_trickle` | good | response head one byte per `trickle_gap_s`, never completed | head never completes |
| `slow_payload` | good | head at once, chunks every `slow_chunk_gap_s` | payload outlasts the turn |
| `late_deadline` | good | first chunk at once, rest after `late_after_s` | late reply past the deadline |
| `revocation` | good | head and first chunk, then holds reading until the peer leaves or `hold_s` | no write after `mark("...")` |
| `cancellation` | good | same hold | no write after `mark("...")`, bounded teardown |
| `redirect` | good | 307 with `Location` on `redirect.fixture.test`, clean close | no second dial |
| `truncated_tls` | good | declared body longer than sent, TCP shutdown with no `close_notify` | TLS EOF error, never clean EOF |

Cancellation during dial is `handshake_stall`; cancellation of an established
turn is `cancellation`. Certificate revocation is not modelled: `revocation`
means caller side authority revocation of a running session, observed as zero
application bytes after the mark.

## Python API (import `fixture` and `pki`)

```python
pki = Pki.generate(private_dir)            # creates private_dir/pki; Pki.open(path) reuses
with Fixture(pki, "ok_stream", port=0,
             expect=Expect.for_body(body, origin=None),   # sni, method, path, host, origin, sha, len
             timing=Timing(...), reply_chunks=[b"..."],
             lifetime_s=30) as fx:
    fx.port, fx.address, fx.host_header, fx.origin, fx.ca_pem, fx.redirect_location
    fx.mark("cancel")                       # timestamp an external event once per label
    fx.wait_accepted(n, timeout); fx.wait_connection(index, timeout)   # bools
    fx.snapshot()                           # live view, final=False
    obs = fx.finish()                       # stop + final evidence (raises ObservationError)
    fx.evaluate()                           # [] or codes like "c1:host", "unexpected_connection"
    fx.app_bytes_in_after("cancel", 1); fx.bytes_out_after("cancel", 1)
```

Observation (`obs`): `scenario`, `final`, `address`, `accepted`, `second_dial`,
`marks`, `errors`, and one record per connection with: `sni`, `alpn`,
`tls_version`, `handshake_completed`, `handshake_error` (exception class),
`handshake_reason` (OpenSSL reason token or `OTHER`), `handshake_bytes_in`,
`handshake_bytes_withheld`, `handshake_bytes_sent`, `request_method`,
`request_target`, `host_values`, `origin_values`, `content_length`, `head_bytes`,
`app_bytes_in` (decrypted bytes only), `body_bytes_in`, `body_sha256`,
`request_head_complete`, `request_complete`, `request_error`,
`app_bytes_after_request`, `bytes_out`, `chunks_sent`, `terminal_sent`,
`close_kind` (`close_notify`, `truncated_no_close_notify`, `hold_expired`,
`trickle_ended_incomplete`, `stall_expired`, `fixture_stopped`, `dropped`, ...),
`peer_close` (`eof_clean`, `eof_truncated`, `reset`, `tls_error`),
`aborted_by_peer`, `write_error`, `overflow`, `internal_error`.

Handshake versus data: `handshake_completed` is true only after the server side
Finished is verified. `app_bytes_in` counts decrypted application bytes only,
so refusal scenarios must show `handshake_completed == false` and
`app_bytes_in == 0`; TLS record bytes of the stalled handshake are reported
separately in `handshake_bytes_*`. `evaluate()` encodes these expectations per
scenario (`REFUSED_SCENARIOS`, `HEAD_ONLY_SCENARIOS`) and returns codes only.

## Command line for the sibling Odin harness

```
python3 -B tests/provider_transport/loopback_tls/fixture.py pki   --dir <private run dir>
python3 -B tests/provider_transport/loopback_tls/fixture.py serve --dir <private run dir> \
    --pki-dir <private run dir>/pki --scenario <name> --port <assigned> \
    [--body-sha256 H --body-len N --path P --host H --origin O --max-connections 1 \
     --lifetime S --out FILE]
```

* `serve` prints one JSON `ready` line on stdout (`port`, `host`, `origin`,
  `redirect_location`, `ca`) and then reads stdin lines: `mark <label>` and
  `stop`. EOF on stdin or the lifetime also stops it.
* On stop it joins its threads, writes the observation JSON (mode `0600`,
  default `<dir>/observations.json`) and prints a `done` line with `failures`
  (the `evaluate()` codes) and `error`. Exit status: `0` evidence trustworthy
  (inspect `failures`), `2` usage or PKI error, `3` fixture or observation fault.
* The harness drives the Odin client with `ca` as its only anchor and a
  test-only socket adapter that maps the selected synthetic tuple to
  `127.0.0.1:<port>`, verifies the actual local peer, and sends the `mark`
  line at the moment it cancels or revokes. It then asserts on the `done` line
  and the observation file: SNI, POST, Host, origin, body digest, streamed
  reply, zero application bytes for refusal scenarios, `second_dial == false`
  for `redirect`, and bounded elapsed time on its own clock.

## Self check

```
mise exec -- python -B tests/provider_transport/loopback_tls/selfcheck.py [--dir EMPTY_DIR]
```

Run with `TMPDIR` set to the private run directory. It generates a PKI, runs
every scenario against a stdlib client trusting only the harness CA, includes
positive controls (other CA trusted, late write detected, second dial counted,
wrong expectation flagged, injected internal fault fails closed), asserts that
no fixture thread survives each case, and exits non-zero on any failure.

## Not covered here

Not run in this stage (the coordinator runs the self check). The fixture does
not exercise the Odin client, the native resolver, the socket adapter or the
CLI; certificate revocation lists and OCSP are out of scope. A Python client
cannot show how the pinned Odin client reports each condition, only that the
peer behaves as specified.

## Odin adapter check (check.py)

`python -B tests/provider_transport/loopback_tls/check.py` (repository root, no
arguments) drives the real `http.new_request`, `pt.dialer` and
`http.perform_with` against this fixture. The driver requires exactly 33 cases
per mode. The default run uses `-o:none` for 33 cells. `ODIN_CHECK_RELEASE=1`
runs `-o:none` and `-o:speed` for 66 cells.
Design, frozen case table and the complete list of test-only substitutions
(S0-S6): [adapter-design.md](adapter-design.md), [cases.json](cases.json).

* Launch mode: the host is built with `-define:NOKO_LAUNCH_ACCEPTANCE=true`;
  without it `reserve` returns `Not_Activated` and every dial fails closed.
* The real package is never edited. A disposable copy under `.raven` gets the
  edits S0-S6 and three `templates/harness_*.odin` files; the driver verifies
  the stage byte for byte against the originals before building.
* Trust: each case writes its own synthetic CA as `anchor.der` in its private
  case directory. The private helper sets it as the only anchor on that one
  trust object. Nothing is installed; chain, hostname, expiry and revocation
  settings are production.
* `adapter-manifest.json` holds the reviewed digests of every input. It is
  written once at review time by `make_manifest.py` (not part of the gate) and
  never by `check.py`; `check.py` fails on any drift or if it is missing.
* Fixture additions used here: `Pki.generate(..., domain=)` and
  `Fixture(..., deny_sni=)`; defaults are unchanged.

The frozen table includes the three typed destinations and nine cases from
[`typed-cases.json`](typed-cases.json). Each case runs in every enabled mode.
The positive cases require a 200 stream with the exact SNI, Host and POST
origin. The wrong SAN and unknown CA cases require `Tls_Validation` in
`Handshake` and zero application writes.

| SNI and Host | Configured origin | Successful stream | Wrong SAN | Unknown CA |
| --- | --- | --- | --- | --- |
| `openrouter.ai` | `/api/alpha/decisions` | `valid_openrouter_decisions` | `wrong_san_openrouter_decisions` | `unknown_ca_openrouter_decisions` |
| `openrouter.ai` | `/api/alpha/extractions` | `valid_openrouter_extractions` | `wrong_san_openrouter_extractions` | `unknown_ca_openrouter_extractions` |
| `api.typesafe.ai` | `/v1/systemone` | `valid_typesafe_systemone` | `wrong_san_typesafe_systemone` | `unknown_ca_typesafe_systemone` |
