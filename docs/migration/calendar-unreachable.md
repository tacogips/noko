# Calendar connection refusal and retry evidence

## Verdict

Fix the fixture in `tests/calendar/check.py:452–461`. Keep the assertion.
On Darwin a TCP socket bound to 127.0.0.1 but never connected or put into
listen mode does **not** reliably elicit refusal. The original test can
even pass after four kernel timeouts. There is no evidence for changing
Calendar, transport, the pinned client or any deadline.

The reported failure at a721a5c3 reached line 460 after exit 5. The actual
pair was suppressed by `failure` (191–193) and
`tests/connector_base/evidence.py:71–75`. Its precise value and the process
schedule on that run are unknowable from that report. The current checkout
8fa4edc3 has the same Calendar case, connector and Darwin dialer. The
intervening transport changes include response framing, which a refused
connection never reaches.

## Focused evidence

Complete foreground logs under this checkout's ignored `.raven/`, with
final process statuses. The private driver used the gate's unoptimized
build, synthetic grant, local PKI and explicit loopback grants. No CLI
binary was needed for these cases.

| Log relative to .raven | Exit | Observation |
| --- | --- | --- |
| calendar-design-baseline.log | 0 | Original case selection passed 4/4. not_reached took 31.5 s. |
| calendar-design-socket.log | 0 | A two-second connect_ex probe on the held bind returned EAGAIN. Releasing it gave immediate ECONNREFUSED. Releasing before the command would race another binder. |
| calendar-design-bound.log | 0 | Nonblocking connect on a held bind returned EINPROGRESS, then poll reported readiness at 7.805 s with SO_ERROR ETIMEDOUT. |
| calendar-design-deadline.log | 1 | Controlled reproduction of the closed port mismatch. Exit 5, TEMPORARY, timeout, no pauses. |
| calendar-design-reservation.log | 0 | Four fresh connections to the established local endpoint below got ECONNREFUSED. Ordinary competing binds failed with EADDRINUSE. Explicit SO_REUSEADDR could bind on this host. |
| calendar-design-connected.log | 0 | Same driver and CREATE against that endpoint returned the exact connection failure in 0.03 s with [500, 1000, 2000]. Refusal probes before and after and the wrong-SAN row passed. |

For the deadline experiment only, use Case.put and the original held bind.
After Case.start hands off the run child, suspend just that child with
SIGSTOP after 0.5 s, resume in finally with SIGCONT after 10.2 s and
collect normally. Apply the original failure comparison. This models a
missed deadline without changing the program. Do not add scheduling delays
or signals to the gate. The unmodified socket probe independently exposes
the fixture error without needing to reproduce scheduler timing.

At `odin/connectors/transport/dial_darwin.odin:102–116` a nonzero SO_ERROR
on readiness becomes Connect, including the observed kernel ETIMEDOUT.
If the poll loop instead sees the deadline first it returns Timeout
(default connect budget ten seconds, `transport.odin:143`). The grant
selects one local address at dial_darwin.odin:150–153. Transport preserves
both categories (transport.odin:451–454). Calendar reports the specific
text via `odin/connectors/calendar/run.odin:119–129` and
`odin/connectors/transport/policy.odin:39–42`. This explains both the slow
pass and the reproduced mismatch.

## Invariant and edits

Preserve the change table in `docs/migration/noko-calendar.md:172–180`,
`change.odin:56–76` and `run.odin:375–385,399–435`. For a fresh grant and
repeated unsent Connect, four attempts alternate with exactly three waits.
Only resolution and connect are transient unsent failures. Timeout and
certificate rejection stay distinct and do not earn that retry. A lost
answer or 5xx gives unknown outcome, never a replay of the change.

1. **tests/calendar/check.py**. Replace only the port setup in not_reached
   with a small context manager. Bind a temporary IPv4 TCP listener and a
   separate client each to 127.0.0.1 port zero, without reuse options.
   Listen with backlog one on the helper only, connect the client to it,
   accept once and close the listener. Keep both connected sockets open
   through driver completion and assertions, using context managers on all
   paths. Target the **client's local port**. Its established connection
   matches only its existing peer. There is no listener for a new tuple.
   This holds the port against ordinary allocation without a close/rebind
   gap. Do not claim exclusion of deliberate reuse. Immediately before
   and after the command use a fresh local TCP probe with a bounded
   two-second socket timeout and require connect_ex == errno.ECONNREFUSED
   once each. Any other result fails the fixture. Never choose another
   port on failure. Send no bytes. Keep Case.noko, CREATE, exit 5, exact
   TEMPORARY and `Google was not reached (connection failed). Nothing was changed.`
   and the exact pause list. Retain the independent wrong-SAN server,
   exact certificate error, empty pauses and zero requests at 462–466.
2. **tests/calendar/driver/main.odin**. Count actual attempts independently
   of the pause file. Add an optional expected API dial count to Config
   (28–41), zero disabled for existing callers. Pass four and one respectively
   from the two rows above. Use the existing Test_Setup.dialed hook
   (transport.odin:44–52, dial_darwin.odin:170,176) in trust at 102.
   For these rows require the two grants in Case.start order (check.py:138–143),
   check target port range before conversion, and count only the granted
   IPv4 loopback API tuple. Fail on any other dial including token renewal.
   Use a process-local bounded counter with an excess sentinel, no allocation,
   one synchronous driver command, no new threads. Check after calendar.run
   and watcher stop (driver:169–172), fail with a fixed diagnostic on
   mismatch. Python's probes never enter this counter. Retain all pause
   recording and normal output checks.
3. In the two Python rows keep the exact pair comparison via failure.
   Give it a fixed safe label selected from exact known pairs for connect,
   timeout, certificate or other, with the row name and whether pauses
   matched. Never interpolate child text, arbitrary codes, requests,
   addresses, credentials or config. Keep scan, teardown, canary checks
   and shared evidence helpers unchanged.

The new precondition fails on the old held bind (EAGAIN instead of
ECONNREFUSED) even when the old product assertion passes. The connected
fixture passed both probes and original assertions in the experiment.
The new count check still needs implementation and verification. As a
negative control in private scratch, ask for three dials on the four-dial
row and require the fixed count failure. Confirm a synthetic timeout pair
still fails the exact comparison without exposing its payload. Keep all
existing categories, model replay, proofs and mutation controls intact.

## Verification plan

For development only, use the following focused selection from the checkout
with ODIN_CHECK_RELEASE unset and prepared local TLS sources. This is the
baseline selection above. Capture complete output and exit status. The
unused CLI path is never executed by these four cases.

```sh
mise exec -- sh -eu -c '
root=$(python -B scripts/odin_paths.py)
d=$(mktemp -d "$root/run.XXXXXXXX")
trap "rm -rf \"$d\"" EXIT
export HOME="$d" TMPDIR="$d" TMP="$d" TEMP="$d"
. scripts/check-modes.sh
python -B vendor/odin-http-client/scripts/prepare_tls.py
driver="$PWD/.raven/calendar-design-driver"
odin build tests/calendar/driver -vet "$check_plain" -out:"$driver"
python -B tests/calendar/check.py case "$driver" "$d/unused" "$d/run" not_reached lost_answer server_error answer_unread
'
```

The sealed verify node runs the complete batch once on the reviewed commit.
No acceptance result is claimed here.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:calendar verify:connector-base verify:check-modes verify:safety
```

The coordinator retains `--all` for integration.
