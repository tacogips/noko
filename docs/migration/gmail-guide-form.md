# Restore the Gmail guide’s Notes section

## Diagnosis at bf31fb9a3813153985f30f384cef26fbfc2be6c9

The defect is in the published guide. `odin/guides/guides.odin:42` embeds
`odin/guides/text/gmail.md` verbatim. Commit `8970d67c` replaced the Notes
heading at parent line 28 with `## Mailbox changes` at current line 27.
The launch and node policy reports describe the same regression.

The shared contract in `odin/guides/guides_test.odin:32-54` requires exactly
one standalone level-two heading each for Commands, Examples and Notes, in
that order. Gmail still has the first two at lines 5 and 21. In
`guides.every_body_has_the_form` the missing newline-delimited Notes
heading produces both failures.

- Line 39 counts zero occurrences where one is required.
- Line 41 compares the missing heading’s index (-1) with the positive
  Examples offset. The order comparison therefore fails too.

The check correctly protects the same structure for all 57 guides. One
Notes heading after Examples satisfies both predicates without moving
either existing section or adding a Gmail exception.

## Exact edit

This design and `odin/guides/text/gmail.md` are the only files in scope.
In the latter replace line 27 alone with the following block, keeping
the surrounding blank lines.

```markdown
## Notes

For account sign-in, see `noko help google`. For draft and send commands, see `noko gmail --help`.

### Mailbox changes
```

Keep lines 1–26 and 28–59 byte for byte. This preserves the default
account, all 11 command lines, the labels example and the entire mailbox
section under Notes. Compare the diff against the base to confirm all
13 operations, operands, three grants, scope and account rules, exact
confirmation targets including batch order, label protections, permanent
deletion warning and three mailbox examples survive. Keep both recovery
instructions distinct. Inspect the mailbox on an unknown outcome. Never
repeat an accepted change because its receipt failed. Keep the mailbox
exit codes and cancellation boundary intact.

The parent guide at `8970d67c^:odin/guides/text/gmail.md:30-32` correctly
points to Google sign-in (`odin/guides/text/google.md:8,20`). Its opening
and remaining notes describe an obsolete build. The host opens credentials
and transport and dispatches reads, writes and mailbox operations
(`odin/cmd/noko/gmail_darwin.odin:102-126,144-175,198-205`).
The usage text documents draft, send and gated mailbox operations
(`odin/connectors/gmailcli/gmailcli.odin:21-59`). Omit the claims that
every route refuses and that writes are unavailable. Success 0 and usage
2 survive in the current guidance. The old blanket failure code 1 is
incorrect under `odin/connectors/gmail/gmail.odin:107-123`.

## Evidence and acceptance

The initial selector probe exited 1 on unsupported flags before running
tests (complete log `.raven/completion/gmail-form-before.log`). The corrected
offline package probe used a private HOME and scratch directory, with
`ODIN_CHECK_RELEASE` unset and the mode from `scripts/check_modes.py`.

```sh
odin test odin/guides -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/completion/gmail-form-unit
```

Exit 1, eight tests finished, only `guides.every_body_has_the_form` failed,
at both lines above. Complete log in `.raven/completion/gmail-form-unit.log`.
The unchanged test must pass after the edit. Preserve the exact title,
printable ASCII, 400-byte line bound, 8192-byte body bound and single
terminal LF. No test, count, dispatch check, rendering boundary, proof
or mutation control changes.

The automatic verifier runs the following batch once on the sealed commit.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:help-guides verify:check-modes
```

Require both tasks to exit zero with complete logs and paths recorded.
Keep private HOME and temporary directories, offline execution and default
unoptimized modes. No live account, network, window or credentials are
needed. The coordinator reserves `--all` for integration. Post-edit
verification remains pending.
