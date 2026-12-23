# Workflow manifest validation

First design for `Cli.workflow.manifest-validate`. The gap stays open.
Require explicit approval from read-only design review before implementation.
The reference is Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
especially `workflow/manifest.rs`, `noko-pkg/src/manifest.rs`,
`cli_workflow_paths.rs` and `manifest_contract.rs`.

## Ownership

Insert one exact `workflow manifest validate` branch before the workflow
fallback in `odin/cmd/noko/main.odin`. Keep every old line in order.
Pass the tail to the existing `pkgcli` import. Leave other routes,
operator tables, package claims and old spellings alone.

Keep a thin file and stream adapter in `odin/pkgcli`. Expose a synchronous
command and a pure byte validation entry for independent consumers.
Keep parsing and decisions independent of transport and tests.
Share the private decoding stages of `manifest.odin` with `decode_manifest`.
Use one `parse_json` pass, the existing `MANIFEST_FIELDS` and
`normalize_object` machinery in `schema.odin`, and `pkgview` predicates.
Extend shared checks with explicit workflow policy where behavior differs.
Keep the tree private. Do not fork the parser or call another program.

Keep `capture_darwin.odin` on the existing package policy. Preserve its
errors, digest metadata, selection expansion and dependency restrictions.
Workflow validation accepts plugin kind, repeated valid dependencies and
typed pins. It never discovers roots, reads siblings, walks selections,
checks payloads, verifies signatures, installs or executes anything.

Borrow argv and bytes for the call. Release file handles, buffers and
scratch allocations on every return. Clone streams into the caller's
allocator with `owned`. Destroy the `Outcome` once with `outcome_destroy`.
Allocation failure must release partial results and never publish success.

## Ordered decision

1. Parse the entire tail before file access. Accept one positional FILE
   with interleaved `--working-dir DIR`, `--output json|text` and
   `--executable`. Default to cwd, text and false. Last valid values win.
   Repeating the switch keeps it true. Stop at the first error.
   Exit 2 with empty stdout. Preserve `missing manifest path` at end,
   `invalid manifest arguments` for extra operands or unexpected tokens,
   `invalid output format` and `unsupported option --FLAG`.
   Apply the removed flag diagnostic first for `--workflow-definition-dir`,
   `--session-store`, `--mutable` and `--exclude-mutable`.
   Match Rust Scanner and `consume_value(true)` for missing values.
   The supplied command excerpt omits Scanner internals. Pin empty,
   attached, option-like and terminator cases against reviewed scanner
   evidence before claiming exact parity. Keep unresolved cases open.
2. Join cwd, DIR and FILE in order. Absolute components replace the base.
   Do not change cwd or canonicalize through the filesystem. Only the
   exact final basename `riela-package.json` selects Riela. Every other
   name selects Noko. Read only the requested file. Report the OS error
   directly, including `No such file or directory (os error 2)` and
   `Is a directory (os error 21)`.
3. Reject malformed or trailing JSON and duplicate keys at every depth.
   Check unknown keys in Rust `workflow_keys` order with indexed paths.
   For Noko, a present integrity field lacking both algorithm keys fails
   with `missing integrity algorithm` before typed decoding, even for null.
   Decode types before semantic checks. Preserve Rust `INVALID_MANIFEST`
   reasons and first failure. Never substitute a package operation error.
4. Check name, version, integrity, legacy checksum, directories, workflow
   selections, skills, plugins and dependencies in that order. Check each
   dependency's pins before its ID. Only then apply execution policy.
   Detect `native-bundle` in any direct plugin's `execution.kind` or
   dependency pin's `executionKind`, including aliases and optional pins.
   Noko rejects during decode. Riela accepts inspection and rejects only
   with `--executable`. Emit the exact Rust diagnostic below.

   ```text
   D20: legacy native-bundle execution is unsupported; migrate to noko-plugin.toml
   ```

5. Read, decode and execution failures exit 1. All refusals write the
   diagnostic to stderr with a newline and no success body in either mode.
   Success exits 0 with empty stderr and exactly `manifest is valid` or
   `{"valid":true}` followed by one newline.

## Typed contract

- Require a string name. Each component matches `[a-z0-9][a-z0-9._-]{0,79}`.
  Allow a single optional `@owner/` prefix. Require a nonblank string
  version for Noko. Riela allows absent or null version. Reject blank
  versions in both. Do not impose semantic version syntax.
- Follow the pinned camelCase structs recursively. Reject alias collisions,
  wrong scalar or array members, invalid enums and out-of-range u64 values.
  Default kind to workflow and map node-addon to plugin. Accept
  `minimumRielaVersion`, `addons` at both levels and `digestAlgorithm`
  as aliases. Ordinary optional fields allow null. Defaulted nonoptional
  fields reject null. Present tags always require string arrays.
  Workflow details require description. Check metadata lists, loop fields,
  environment names or records, capability names, grant booleans,
  execution kinds and signature keyId and signature strings. Preserve
  environment defaults of required true and secret false.
- Noko requires integrity with explicit `sha256`, format
  `noko-pkg-sha256-v1` and literal `sha256:` plus 64 ASCII hex digits.
  Riela may omit integrity or default its missing algorithm to sha256.
  With absent format it also accepts prefixed or bare 64 hex digits.
  Never upgrade a bare digest to v1. Only Riela allows the paired
  `checksumAlgorithm` of `md5` and 32 hex checksum. Reject partial pairs.
- Require safe package-relative paths. Reject traversal, backslashes,
  colons and controls. Allow dot only for directories and selection paths.
  Require a known skill vendor, nonblank skill name and sourcePath.
  Direct plugins require sourcePath. Check entrypoint and containerfilePath
  when supplied. Both plugin forms require nonblank versions and canonical
  names for Noko or nonblank names for Riela. String dependencies and
  details with packageId require canonical IDs distinct from self.

## Acceptance and proof

Run the real pinned Noko binary in debug and `-o:speed` with established
Odin flags. Compare status and both streams byte for byte. Use the Rust
fixture below with default output and with `--executable` in both modes.

```json
{"name":"@owner/example","version":"1.2.3","integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
```

- Add the Rust dependency `{"packageId":"dep","plugins":[{"name":"native","version":"1","executionKind":"native-bundle"}]}`.
  Test both sources with and without the switch. Repeat with the Rust
  node-addon, MD5 and direct native execution fixture. Change the kind to
  declarative as a control. Try name-only legacy bytes under exact, case
  variant, suffix and arbitrary names with both sibling files present.
- Exercise missing fields, `../outside`, blank versions, short digests,
  wrong format, uppercase hex, bad checksum pairs, `../escape`, self IDs,
  invalid pins and duplicate name keys. Test omitted, empty, null, scalar
  and mixed tags at all three locations. Reject `extra` at
  `/dependencies/0/plugins/0/capabilityGrant/read`. Pair valid full
  metadata with single-field type and required-field mutations.
- Cover relative DIR from a different cwd, absolute overrides, missing
  files and directories. Cross malformed argv with unreadable targets,
  unknown keys with missing algorithm and invalid IDs with native pins.
  Probe repeated flags, missing FILE and values, bad output, extra tokens,
  removed flags and neighboring workflow and package commands.
- Import the public API from a separate Odin package. Check dependency
  closure with the package design helper, private access refusal, allocator
  failure, leaks and repeated good/bad/good calls. Vary names, digests and
  paths to expose fixture constants. Compare cwd and fixture snapshots
  before and after every outcome. Restore probes and rerun controls.

Prove in pinned Lean 4.36.0 with warnings fatal and no proof escapes that
the ordered decision returns success iff argv, read and validation succeed
and either no native entry exists or the basename is exactly legacy and
execution was not requested. Prove first-error priority and output selection
using the same equality, presence, length and source comparisons as Odin.
Run concrete boundary examples. State JSON and OS observations as inputs.
The theorem does not certify parsing or file IO.

Model init, parse, resolve, read, decode, execution check and terminal
outcomes in Quint. Record operation and inputs after each step. Witness
each refusal and both successes deterministically. Assert no read after
usage failure, at most one read and no writes or launches. Replay traces
through public production decisions from a separate consumer. Compare
stage, source, read count, reason, status and streams from init onward.
Never derive actuals from expected fields. Require rejection of basename,
precedence, ignored pin, inverted switch and output mutants. Restore the
baseline and replay it. Retain seeds and minimized failing regressions.

## Integration

Add only `verify:workflow-manifest` once to `test.depends` in `mise.toml`.
Preserve all existing tasks, imports, order, proofs, gitlinks, Sonnet 5.6
and SQLite through Hako. No Turso. Fail closed on missing pinned tools.
Resolve the build root with `python3 -B scripts/odin_paths.py` before HOME
changes. Use a private run for TMPDIR, TMP and TEMP. Keep generated builds,
traces and synthetic fixture scratch separate under private checkout
`.raven` runs. Isolate HOME, XDG and any test databases there. No real
homes, secrets, services, network, UI, symlink roots or broad cleanup.
Remove only owned artifacts.

Verification owns the diff, host vet, joint input and proof checks and
`mise run --jobs 1 verify:workflow-manifest ::: verify:local-package-contracts`.
The coordinator owns integrated `mise run test`. Record final exits and
complete log paths separately. Leave missing evidence or unsupported
states open and fail explicitly. No checks have run for this design.

## Implementation notes

The route, decoder, tests, proof, model and task are written. The implementer
could not run the compiler or any check. Treat every claim as unverified until
the verify step passes.

`odin/pkgcli/workflow.odin` holds the decision. A `Workflow_Reader` is the only
file port. `workflow_darwin.odin` supplies the real reader. The package decoder
shares `parse_json`, `normalize_object`, the field tables and
`lacks_algorithm`. Tests live in `tests/workflow_manifest`. The Lean file and
the Quint model live there too.

The `Gap` entries below stay open.

- Gap. Serde error text is not reproduced. Syntax and duplicate key failures
  print `malformed JSON`. Type failures print `unsupported or malformed field`.
  Both keep the `INVALID_MANIFEST` prefix and the pinned order.
- Gap. Scanner internals were not available. The two diagnostics for a missing
  value and for a value that starts with `-` are choices of this port. Attached
  values, short options and the terminator are `invalid manifest arguments`.
  Exit 2 is pinned. The text of these cases is not claimed as parity.
- Gap. With several unknown keys in one object the first in file order is
  reported. The reference order depends on its JSON map feature.
- Gap. The reference may decode a JSON array as a struct by position. This
  port rejects such arrays.
- Difference. A manifest larger than 16 MiB fails with
  `manifest exceeds 16 MiB`.
- Untested. A failed scratch allocation is recorded and refuses success. Only
  the failing result allocator has a test.

The replay takes one model step for each invocation. The stage names the phase
that stopped it. Mutants distort replay inputs. They do not patch production.

## Integration notes

Shared files are `odin/cmd/noko/main.odin`, `odin/pkgcli/manifest.odin`,
`odin/pkgcli/run_other.odin` and `mise.toml`. The route sits before the
`workflow` fallback. Add `verify:workflow-manifest` once to `test.depends`.
