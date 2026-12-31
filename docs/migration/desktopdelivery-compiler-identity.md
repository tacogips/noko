# Darwin delivery compiler identity

## Decision

Keep the `mise.toml` pin at `dev-2026-12`. It already selects the requested
December nightly. Extend only the version grammar in the offline exporter
and Darwin builder. Every different artifact requires fresh observation,
independent offline review and a matching whole-toolchain SHA-256 pin
before use, even when its version output is identical.

## Checkout evidence

| Observation for the tested checkout | Recorded value |
| --- | --- |
| Complete stdout bytes from `odin version`, with one final LF | `odin version dev-2026-12-nightly:709b1cf\n` |
| SHA-256 of the complete mise `odin` executable, in lowercase hex | `5b09fae2e18af1c678cc3a3493ccdf57a071921587bb56c0eb190f6915c3a222` |

The supplied `version.txt` records these bytes and digest for the physical
mise executable. `delivery-use5.log` records the exporter refusal. Both
current parsers reject the hyphen immediately after the month. The exporter
stops before delivery, so the second refusal follows from reading the Darwin
code. The incoming offline review covers the earlier export and handoff at
`ac57a619d77f463fa32f714a8b6b34d7024d1c36`. Its `observation.json`
identifies the source, whole toolchain and six Apple link tools for that
candidate. None of these files supplies runtime authority or approves a
new revision.

## Invariant

After the existing authority and input checks, require a successful version
probe with zero exit, empty stderr and complete stdout. Both implementations
must match the entire byte sequence against this grammar.

```text
stdout  = "odin version dev-2026-12" (legacy | nightly) LF
legacy  = empty | (":" | ASCII_SPACE) non_LF_byte*
nightly = "-nightly" (":" [0-9a-f]{7,40})?
LF      = 0x0a
```

Preserve the legacy branch exactly, including empty tails after a colon or
space. Only a hyphen immediately after the month selects the new branch.
Accept the literal December nightly alone or with one colon and 7 through
40 lowercase ASCII hex digits, covering the observed abbreviation through
a full SHA-1 Git ID. Require exactly one final LF. Never trim, decode,
normalize case or ignore trailing bytes.

The Git ID and raw executable digest above document this checkout only.
Neither becomes a production constant. The existing mandatory tree hash
covers the staged compiler and its dependencies. Do not add a second
executable hash, infer authority from stdout or reuse a previous artifact's
approval for a new one.

## Enforcement

1. In [export.py](../../tests/native_completion/services/export.py) keep
   `handoff`'s pinned stage driver, tracked revision and gitlink checks,
   prepared inputs, arm64 checks, both independent snapshot comparisons
   and Apple manifest comparison before the version probe. Keep
   `--observe` returning candidate data without probing Odin or launching
   delivery. In execution mode retain the absolute staged `toolchain / "odin"`
   and sandboxed `run_probe`. Use one bytes `re.fullmatch` in a private
   predicate with the pattern
   `rb"odin version dev-2026-12(?:[: ][^\n]*|-nightly(?::[0-9a-f]{7,40})?)?\n"`.
   Reject a mismatch before `run_child`. Preserve child status, teardown,
   link-tool and successful-run tree rechecks.
2. In [build_darwin.odin](../../odin/desktopdelivery/local/build_darwin.odin)
   extend only `has_pinned_version`. Reuse its prefix, length and final LF
   checks and existing legacy cases. In the new `'-'` case borrow the slice
   after `ODIN_BUILD_VERSION` and before the LF. Consume exactly `-nightly`,
   then accept an empty remainder. Otherwise require a colon, check the
   remaining digit count before indexing and scan each byte for ASCII
   `0`–`9` or `a`–`f`. No allocation or retained slice is needed.
   Preserve `verify_inputs`, the 0755 regular tool check, capture limits,
   `run_child` errors and cleanup. Keep `compiler_invocations` checking only
   the captured stdout slice and returning `.Unsupported` for a bad version,
   exit status or stderr before any role starts. Preserve per-role directory
   and leaf revalidation, `.Stale` on changed custody and the owner's single
   `finish_node` with separate cleanup reporting. No failed build publishes
   a pin.

Keep the [original contract](desktopdelivery.md) and
[build and stage grants](desktopdelivery-build-stage.md). Use only the
granted private tree, never PATH lookup, a home-relative fallback, a
reported compiler path or a caller override. Keep the frozen
tree assumption for path-based execution. Preserve the
independent pre/post source and toolchain verification, including SDK,
libraries, linker inputs and prepared dependencies. Preserve source
selection and exceptions, VERSION and check-only test authority, build
modes, all bounds, role arguments and canonical receipts. No new public
API, package, record field, grant, state transition or proof obligation
is needed for this byte comparison.

## Regression and acceptance plan

* Keep every existing test and expectation. Add matching byte tables in
  `tests/native_completion/services/test_export.py` and a Darwin test in
  package `deliverylocal` beside the builder. Exercise the production
  predicates with independent literal expectations. Retain bare legacy
  output, empty and nonempty colon and space tails, opaque non-LF bytes
  and invalid legacy boundaries.
* Accept the exact LF-terminated December nightly with no suffix, the
  recorded line above, a different seven-digit ID, eight digits and
  forty digits. Reject an empty suffix, six or forty-one digits, uppercase,
  non-hex bytes, a second colon, space separators, other months or years,
  other nightly labels and extra text. Test trailing whitespace, NUL,
  CRLF, missing LF, embedded LF, doubled LF and extra lines on both new
  forms. Keep these suffix restrictions local to the nightly branch.
* Exercise handoff with valid fixture pins and each accepted nightly form.
  Change compiler bytes while keeping the same reported version and the
  old toolchain pin. Require rejection before probing. Keep zero compiler
  probes on either exporter snapshot mismatch and in observation mode.
  Cover probe failure, stderr and malformed output with no delivery child.
  Exercise Darwin refusal before the role loop and absence of a published
  record. Keep alias, wrong image, grant, stale source and toolchain controls.
* The coordinator runs the existing exporter suite plus added cases,
  Darwin local tests, vet, safety, package and importer checks, including
  `odin/cmd/noko-desktop-delivery`, `tests/desktop_delivery/build_stage`,
  install and deskproof consumers. Both the command and stage driver call
  `local.build`. Rebuild and independently pin the affected consumers.
  Observe the exact candidate revision afresh and independently review
  both tree pins and Apple tools before private offline replay through
  `export.py` and `tests/native_completion/services/delivery.py`. Never
  inherit the old observation as approval. Require real three-role builds,
  both version fixtures, staging, inspection, relocation, CLI and storage
  probes and all original negative controls. Retain the existing formal,
  replay and final integration gates. Record final exit and complete log
  path for each check. All execution remains pending.
