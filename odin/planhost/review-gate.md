# Mandatory review for a local Noko plan

Use `workflow review-run` on macOS when approval must concern the current
revision of the work. Give it a trusted controller executable that verifies
the work, calls the reviewer, applies repairs and prepares the accepted result.
The controller implements the binary protocol below. A general agent command
that writes prose is insufficient. The existing `workflow run` and durable
`--store` commands retain their own routing and hard limits.

```sh
noko workflow review-run \
  --verify check --review judge --repair edit --accept finish \
  --authorize-launch --review-driver "$controller" \
  --workdir "$workspace" --home "$controller_home" \
  --max-steps 6 --deadline-ms 60000 plan.json
```

Supply absolute paths. The workspace must be a canonical, privately owned
directory with mode 0700. The CLI holds a cooperative exclusive lock through
worker shutdown. Keep other writers out of this directory. Only repair may
change the work. Keep controller state and logs outside the work directory.
The lease identifies a directory by device and inode. It cannot prevent an
uncooperative process from changing files in place. The operator is responsible
for the controller and for ensuring that it waits for all of its own children.

## Plan and outcome

The versioned `noko-plan-1` document needs an explicit `maxIssues`, a literal
entry and four distinct agent steps. The role flags map IDs to steps. The graph
must route seed → check → judge, judge match → finish, judge fallback → edit,
edit → check. Finish is the sole sink. Advisory routing is disallowed.
The compiled branch describes topology. A typed judge verdict selects its edge,
even if the reply text happens to equal the branch comparison string.

The seed costs nothing. Each dispatch, including a refused start or the final
accept, consumes a ticket. The smaller of the plan budget and `--max-steps`
applies. A rejection immediately invalidates both facts. A successful repair
increments the revision. Acceptance requires verification and explicit
reviewer approval at that revision within this attempt, then a separate funded
accept ticket and a matching reply. Only publish after the completed command
returns success and a well-formed report with `accepted=true`. A controller
executing the accept stage only prepares a result.

With an initial rejection and a subsequent approval, a budget of five leaves
the accept step pending. Six permits the final ticket. With repeated rejections
the same budgets leave repair and verification pending, respectively.

A completed attempt prints one JSON line with `accepted`, `cause`, `used`,
`charges`, `revision`, `runId` and `pending`. Exit 0 indicates acceptance, or
help when requested. Exit 1 covers incomplete execution, invalid admission and
I/O failure. Exit 2 reports usage errors. A budget stop has cause `step_limit`
and never schedules extra work. The CLI uses a fresh unsigned 64-bit attempt ID
on each invocation. Preserve all bits when decoding the report.

The in-process API in `flowplan/local` provides `review_begin`, `review_advance`,
`review_retry`, `review_release` and a rejected `review_skip`. A slice may pause
the same attempt. A clean limit or convergence stop may be retried by the
operator with new authority, a higher run ID and the same work identity.
Only the revision, prior charges and outstanding repair obligation carry over.
No approval survives retry. The CLI runs a single attempt without persistence.

## Controller protocol

Each launch receives one frame on stdin and writes one frame on stdout.
The child receives the configured HOME and a minimal system PATH. It must
close stdout and exit successfully before the deadline. Use the following
60-byte header, with little-endian unsigned integers and no padding.

| Offset | Bytes | Meaning |
| --- | --- | --- |
| 0 | 4 | ASCII NRW followed by binary version 1 |
| 4 | 1 | Request 1 or reply 2 |
| 5 | 1 | Verify 0, review 1, repair 2, accept 3 |
| 6 | 1 | Request 0 or role-specific reply verdict |
| 7 | 1 | Reserved zero |
| 8 | 8 | Run ID |
| 16 | 4 | Ticket serial |
| 20 | 4 | Compiled step index |
| 24 | 8 | Wave and item, both 32-bit zero |
| 32 | 8 | Work directory device |
| 40 | 8 | Work directory inode |
| 48 | 8 | Work revision |
| 56 | 4 | Payload length in bytes |

Reply with the exact request identity. Verify pass and reviewer approval use
verdict 1, reviewer rejection uses 2, completed repair uses 3 and prepared
acceptance uses 4. Supply UTF-8 without NUL, at most 196,633 bytes of input
or 4,096 bytes of output. Invalid frames, missing verdicts, stale identities,
extra bytes, cancellation and failed child exits cannot commit acceptance.
An operational verification failure ends the attempt. A valid reviewer
rejection follows the repair path.

Run `mise run test:review-gate` for the compiled-plan exercise, real child
processes, ordinary and durable budget regressions, Lean proof, Quint traces
and a deliberately corrupted accepted flag. The offline example controller
and plan builder are in `tests/review_cli.py`. They are test fixtures only.
