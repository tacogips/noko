# Darwin mount snapshot storage

## Baseline and verdict

At `b9ae98de202716dfc51c36b243124bbdc256a4cc`, the product puts a full
`Mount_Table` in the frame of `screen_mounts` at
`odin/documentcli/mount_darwin.odin:57`. Lines 24–38 fix the aligned record
stride at 2,168 bytes and capacity at 128. The local therefore consumes
277,504 bytes regardless of the number of mounts. The diagnostic correctly
identifies a stack exhaustion risk. No overflow at runtime was observed or
required to establish it. Keep the compiler diagnostic and every expectation.

The focused static probe below exited **1** at 57:2 with just this warning
promoted to an error. Complete log in `.raven/completion/mount-static.log`.
An initial invocation with `-o:none` exited **1** on an unsupported option
(`.raven/completion/mount-baseline.log`). The pinned compiler accepts that
option only for run, build and test. The corrected probe performs no build.

## Invariant and implementation

Preserve the pre-open rule in `docs/migration/repair-document-mount.md` and
`odin/documentcli/model.qnt:146,151,217`. A failed host Open counts once
and permits zero runs. Inside that attempt, only a complete, usable screen
without a covering nonlocal mount permits even opening slash. Lack of memory
means no usable screen. In `odin/documentcli/host_darwin.odin:151–159` the
existing refusal branch already returns `-1, screen` before `open_top`.
A clean screen still requires the full descriptor walk and final checks.
The model covers refusal and dispatch. Storage lifetime and descriptor
ordering are obligations of the Darwin implementation and its tests.

Change only `odin/documentcli/mount_darwin.odin` in production. Replace
line 57 with a captured `allocator := context.allocator` and
`records, alloc_err := make([]Mount_Record, MOUNT_CAPACITY, allocator)`.
On a non-nil error immediately return `.Indeterminate`. On success install
`defer delete(records, allocator)` before the loop. Use ordinary zeroed
typed storage so alignment is preserved and short fake paths remain
NUL-terminated. Only the slice header is local. Keep the original full
slice unchanged until release, including on early returns. Never materialize
a table value, use shared scratch, or reset a temporary allocator.

Keep lines 58–64 unchanged. One allocation serves every bounded EINTR
attempt. The synchronous reader borrows the first element for the checked
`c.int(size_of(Mount_Table))` bytes with `MNT_NOWAIT`. Keep the table type
and all ABI assertions. Errors, exhaustion, zero and counts at or above
128 still refuse before slicing. Only the returned prefix is lent to
`classify_mounts` (118–128). All path views expire before deletion. Only
the enum escapes. Malformed records or missing slash remain indeterminate,
and any covering nonlocal mount in a valid snapshot still refuses regardless
of row order. No signature, dependency, proof or protocol changes.

## Regression

Add a separate test in `odin/documentcli/host_darwin_test.odin` beside
`nonlocal_before_open`. Reuse the synthetic reader (131–153) and fake walk
(246–305). Give the walk a non-nil mount fake with a valid local slash,
the existing partially occupied slots and `fail_open = 2` to bound a
mistaken walk of `/a/b`. Save the initial slots.

Use a test-local counting allocator wrapper following the forwarding pattern
in `cli_test.odin:450–475`. Record requests and frees in fixed scalar fields,
including byte sizes and pointer identity. In refusal mode count the first
request **before** returning `nil, .Out_Of_Memory` (the existing
`failing_proc` at 575–582 counts only successes). Otherwise forward to
the saved test allocator. Scope the context allocator override to a helper
calling the walk or screen, with the wrapper alive throughout. Make all
testing assertions outside that scope.

* Require one 277,504-byte request, zero frees on refusal, one screen,
  zero reads, `-1, .Indeterminate`, zero level, verifies, dups, closes,
  double closes and redirects, and identical slots. Before repair the
  stack table bypasses the allocator, reads the local row and reaches open.
  After repair the allocation fails before any reader or descriptor call.
* In forwarding mode exercise `screen_mounts` with EINTR then local success,
  covering nonlocal refusal, malformed input and retry exhaustion. For each
  require the existing result and read count plus exactly one allocation
  and one matching full-size free through the same wrapper, even for a
  one-row result. Use the existing fake, never real mounts.
* Leave every original assertion, including the independent byte and flag
  checks at 176 and the unique `bypass_mount` witness in
  `tests/documentcli/check.py:66–68`, intact. The clean unit job at
  304–310 runs the new test with fatal bad-memory reporting.

## Verification

Use the inherited internal toolchain, isolated scratch and private HOME,
with `ODIN_CHECK_RELEASE` unset. Repeat the baseline probe after editing.
It must exit zero with no stack diagnostic.

```sh
mise exec -- odin check odin/documentcli -no-entry-point -vet-nil-deref -vet-uninitialized -vet-atomic-access -vet-packages:documentcli -warnings-as-errors
```

For a focused red/green run use the new test name
`mount_snapshot_allocation_lifetime` and a private output under `.raven`.
Obtain the test mode from the repository helper.

```sh
mode=$(mise exec -- python -B -c 'from scripts import check_modes; print(check_modes.tool())')
mise exec -- odin test odin/documentcli "$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/mount-unit -define:ODIN_TEST_NAMES=documentcli.mount_snapshot_allocation_lifetime
```

Run the complete slice once at sealed verification, retaining all proofs,
negative probes and mutation controls. Record the checked commit, final
process and task exits and complete log paths. An incomplete run stays open.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:document-operator verify:safety verify:packages
```
