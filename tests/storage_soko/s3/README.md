# Soko S3 loopback exercise (test only)

Exercises Soko's real pinned `s3.Client` (`vendor/soko/odin/s3`) against a one-run
HTTP fixture bound to literal `127.0.0.1` on an OS-assigned port. It is not
imported by `odin/cmd/noko-storage` or any production build graph, and it needs
no worker change.

## Files

* `main.odin`: package main. Takes one port argument, runs ten calls and checks
  typed results. Fixed clock hook (`2026-01-01T00:00:00Z`), no sleep hook,
  `retries = 0`, plain HTTP allowed only for the loopback literal.
* `fixture.py`: stdlib Python. Binds `127.0.0.1:0`, serves the scripted
  responses, runs the binary once, joins the server thread and closes the
  socket. It never signs. It verifies Soko's `Authorization` against the pinned
  oracle `vendor/soko/tests/signing/check.py` (read-only, loaded by path).
* `check.sh`: builds and runs both with a private run directory.

Synthetic values: access key `EXAMPLE`, secret `fixture-only`, token
`opaque/+==`, region `us-east-1`, bucket `example-bucket`. The oracle accepts
only the first two.

## Cases and exact expectations

| # | Case | Method and target | Result |
| - | ---- | ----------------- | ------ |
| 1 | put | `PUT /example-bucket/dir/a%20b%2B%E6%9D%B1`, body `00 ff 61`, signed `content-type` | size 3, etag `put-tag` |
| 2 | head | `HEAD` same path | length 3, octet-stream, etag, modified time |
| 3 | get | `GET` same path | bytes `00 ff 61` |
| 4 | list page 1 | `GET /example-bucket?list-type=2&prefix=dir%2F&max-keys=2` | two rows, truncated, token `tok+/=&` |
| 5 | list page 2 | same plus `continuation-token=tok%2B%2F%3D%26` | one row, final |
| 6 | delete | `DELETE` same path | 204 |
| 7 | missing | `GET /example-bucket/dir/missing` | `Not_Found_Object`, 404, `NoSuchKey` |
| 8 | malformed XML | list with `prefix=bad%2F`, 200 broken body | `Invalid_Response` |
| 9 | truncated body | `GET .../dir/short`, 10 bytes promised, 3 sent | `Unavailable`, 1 attempt, 0 retries |
| 10 | redirect | `GET .../dir/moved`, 307 | `Redirect_Refused`, no follow-up request |

Every request must carry exactly one each of the signed headers `host`,
`x-amz-content-sha256` (SHA-256 of the captured body), `x-amz-date`
(`20260101T000000Z`) and `x-amz-security-token` (plus `content-type` on put),
with host `127.0.0.1:<port>`. The fixture requires exactly ten requests.

## Commands for the coordinator

From the repository root, once per checkout state:

```sh
mise run build:http-tls        # nested HTTP TLS, pinned helper
sh tests/storage_soko/s3/check.sh # build, run, log (no exec bit needed)
```

Equivalent build step: `mise exec -- odin build tests/storage_soko/s3 -vet -vet-packages:main -out:.raven/storage-soko/s3/s3-exercise`.
The script prints the final exit status and the complete log path
(`.raven/storage-soko/s3/check.log`).

## Open items

* Authored without running anything. The wire expectations (query order, key
  escaping, signed header set, retained failure fields) are derived from reading
  `endpoint.odin`, `client.odin` and `sigv4/sign.odin`. The first coordinator run
  confirms or corrects them. Any mismatch is a fixture fix, not a Soko change.
* No `mise.toml` task yet. Wiring under `verify:storage-soko` is the
  coordinator's step.
* No live S3 or compatibility claim. TLS, proxies, DNS and discovery are not
  reached on this path.
