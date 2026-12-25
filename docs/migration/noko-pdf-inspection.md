# Bounded local PDF inspection

First design. Acceptance is open. Independent read-only design review must
explicitly approve this contract before implementation. Record the verdict
separately. A missing reviewer leaves the gate open.

## Scope and ownership

Follow the PDF row in [connectors](connectors.md). At `a5e62e1`,
`crates/plugins/pdf/cli/src/help.rs` lists five additional read verbs.
`read/src/{validate,embedded,images}.rs` separates structural findings,
attachment sources and page images from publication in `cli/src/io.rs`.
Keep that separation. This slice covers a strict subset of those reads.

Keep the existing `odin/cmd/noko` dispatch to `pdfcli.process_main`.
Let `odin/pdfcli` parse the five exact verbs, take one bounded local
snapshot, render JSON and map exits. Leave other arguments on the existing
path. Preserve info, pages, text, outline, their proofs and public APIs.
Add only the new usage lines to PDF help. Leave registry entries, root
discovery, workflow integration and other routes to their owners.

Add one typed package `odin/pdfinspect`. Expose inspection over borrowed
bytes, a typed publication decision and extraction with an explicit directory
grant. Keep the bounded reader, counters and Darwin handles private.
Use pinned `vendor/odin-pdf` and its public macOS document backend for
page count and geometry agreement after strict preflight. Use public APIs
only. Never reopen the input by path. No dependency or gitlink changes.

The shell retains snapshot backing through the last byte comparison.
The caller supplies the allocator and releases each owned result once.
Copy retained names and rows. Return no owned data on failure. Close each
successful document once after all borrowers finish. Release scratch,
descriptors and native objects on every exit including cancellation.

## Command contract

| Invocation | Success payload |
| --- | --- |
| `noko pdf validate FILE` | `valid=true`, empty `findings` and `pageCount` for the supported structure |
| `noko pdf attachments FILE` | `attachments` in EmbeddedFiles name-tree order then FileAttachment annotations in page and array order |
| `noko pdf images FILE` | `images` for page image XObjects in page order then resource name byte order |
| `noko pdf extract-attachments --output-dir ROOT FILE` | `files` for the complete attachment inventory |
| `noko pdf extract-images --output-dir ROOT FILE` | `files` for the complete image inventory |

Accept `--` before the single literal operand. Reject unknown, repeated,
missing or misplaced options before I/O. Help has no document effects.
Only extraction takes a root. No default destination, force, password,
repair or in-place mode. Emit one bounded UTF-8 JSON line with schema
`noko.pdf.<verb>/1` and empty stderr on success. Empty lists succeed
without creating a directory. Count pages from one and occurrence indices
from zero. Keep repeated uses and charge each one.

Attachment rows carry `index`, `source`, `name`, `subtype`, `filters`,
`encodedBytes` and `decodedBytes`. Prefer UF then F then the tree key.
Support ASCII and strict UTF-16BE with BOM including surrogate pairs.
Reject malformed names. Image rows carry `index`, `page`, `objectId`
as number and generation, `width`, `height`, `bitsPerComponent`,
`colorSpace`, `filters`, `encodedBytes` and `decodedBytes`.
File rows give `sourceIndex`, relative `path` and exact `bytes` count.
Extract decoded attachment bytes and raw image samples. Include the image
row in its file record so callers can interpret the samples.

Stop at the first failure. Return empty stdout and a fixed diagnostic on
stderr without paths, payloads or native error text. Use exit 2 for usage,
3 for denied paths or collisions, 4 for damaged or unsupported structure
with distinct codes, 5 for limits, 6 for encryption, 7 for filesystem
errors and 1 for internal, allocation or reporting failure. Validation
reports the first structural finding code on stderr. Never return a partial
inventory or a successful invalid report. A failed stdout write can leave
a prefix. Report a prior commit explicitly on stderr when possible.

## Admission invariant

All five verbs require the same complete preflight. Admit only a regular
local file through the existing snapshot policy. Check actual bytes read.
Before native open, require a single classic xref, exact startxref and EOF,
one trailer and no encryption. Reject locked input even with an empty
password. Never attempt unlock, recovery, cryptography or bypass.

Walk tokens with checked offsets and bounded stacks. Match every live xref
entry to its object and generation. Reject duplicate keys, overlaps, gaps
containing unexplained syntax, missing references and trailing revisions.
Use direct integer stream lengths and exact delimiters. Never scan payload
bytes for syntax. After parsing, require every indirect reference in the
file, also one that nothing visits, to name a live object with its
generation, and charge each like a visit. Check catalog, page parents, Kids, Counts, boxes, name
pairs, file specifications and resource types. Track active traversal paths
separately from shared references. Treat parent links as checked back edges.
Reject cycles, inconsistent counts, native disagreement and ambiguous input.

Allow only understood structures. Start with blank pages or simple image
draws, direct page resources, embedded file streams and 8-bit DeviceGray
or DeviceRGB images. Require positive dimensions and checked exact sample
length. Check declared embedded size when present. Accept unfiltered streams
and single FlateDecode without parameters using bounded incremental decoding.
Require complete consumption and stream termination. Reject unsupported
filters, predictors, JPEG, JPX, masks, inline images, forms, object and xref
streams, actions, external references and executable content. Never follow
links, launch viewers or interpret extracted bytes. No rendering, OCR,
general PDF conformance, historical wire parity or write operations.

| Inclusive limit per invocation | Ceiling |
| --- | --- |
| Snapshot | 64 MiB |
| Xref slots including free entries, pages, nesting depth | 16,384 slots, 1,024 pages, 32 levels |
| Tokens and reference visits combined | 1,000,000 |
| Inventory occurrences combined, output files | 256 each |
| UTF-8 name, serialized JSON including newline | 4 KiB per name, 1 MiB total JSON |
| Encoded or decoded stream | 8 MiB each |
| Sum of encoded and decoded charges together | 32 MiB |
| Published payloads combined | 16 MiB |

Charge before allocation, traversal, copying or writing. Check remaining
capacity by subtraction before addition. Bound decoder output buffers by
the smaller remaining allowance. Count all streams including page content,
unused streams and repeated decoding. Charge plain bytes on both sides.
Reuse validated bytes for extraction. Never trust a size hint or rely on
checking an unbounded native decode after return. These caps cover the
reader and its outputs. They give no OS memory or time guarantee for
framework internals.

## Publication invariant

One extraction publishes one new directory, `attachments` or `images`,
under an existing explicitly granted absolute private root. Require caller
ownership and mode 0700. Walk from the filesystem root by directory handle
with no-follow on every component. Reject NUL, empty, dot and parent
components. Pin the granted directory identity. Assume exclusive control
of the private root during the call. Refuse any existing destination,
including a dangling link. Never derive paths from document strings.
Generate distinct ASCII leaves such as `attachment-0000.bin` and
`image-0000.bin` from bounded indices.

Precompute the manifest and validate all budgets before staging. Create an
exclusive private sibling directory inside the grant. Use descriptor-relative
exclusive no-follow creates with mode 0600. Handle short writes. Close and
reopen each staged regular file without following links and without
blocking. Require the identity recorded from the creating descriptor, the
owner, mode 0600, a single link, exact length, every byte against the
validated source, EOF and a successful close. Check the complete staged set,
then recheck the stage and file names without following links. Only then allow one atomic no-replace
directory rename with Darwin `renameatx_np` and `RENAME_EXCL`. Fail closed
if unavailable. Never use a check followed by ordinary replacing rename.

Before commit, failure leaves no published batch. Remove a staging entry only
while its name still is the recorded one. Leave anything else and report it.
A creation that fails after making an entry reports whether it may remain;
an existing name is never removed, and only
a collision that made nothing is tried again under another name. A new directory that cannot be opened is
left in place, whatever the error: without a descriptor its name proves
nothing. Admit the per-file tables before the
staging directory exists. Report cleanup failure and possible private residue.
A directory that does not close after the rename leaves the batch published:
the command exits 7, warns that the output was published, prints no result
line and records one failed report. A directory listing whose stream does not
close is a failed listing, so nothing is renamed.
Never remove a competitor or roll back a committed directory. Commit is
the visibility boundary. No crash durability guarantee.

## Offline acceptance

Generate tiny binary PDFs with independent xref offsets and known payloads.
Run real `odin/cmd/noko` binaries in debug and `-o:speed`. Assert exact
exit, streams, schema, row order, file set, modes, lengths and byte equality
against fixture constants. Reopen outputs independently. Exercise all five
verbs, help, literal dash names, option errors and absent grants.

* Cover empty inventories, two pages sharing an image, RGB and gray samples,
  nested name trees, annotation attachments, Unicode including non-BMP,
  duplicate names, traversal-looking labels, NUL bytes and literal
  `endstream` in payloads. Confirm generated leaves stay inside the grant.
* Port the historical truncated xref, one-byte xref drift, page cycle and
  decode exhaustion cases. Reject even the drift Rust repaired with a
  warning. Add broken generations, wrong lengths, invalid Unicode, encrypted
  trailers, remote actions and unsupported filters. Assert no native open
  for encryption and no publication for any refusal.
* Check exact and one-over counters in package tests. Drive real CLI failures
  for deep trees, too many objects and files, compact Flate expansion, many
  individually legal streams over the total and excessive output. Include
  truncated compressed data and image length mismatch.
* Exercise input links, root and ancestor links, dangling destinations,
  occupied directories, unsafe modes and a competing create at rename.
  Preserve sentinel bytes and identities. Inject short writes, same-length
  corruption, truncation, extra bytes, link substitution, close, cleanup,
  cancellation and post-commit reporting faults through the production
  effect boundary. Check allocator failure at each ownership transfer and
  balanced releases with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` in both modes.

## Proof and integration gates

Prove in `odin/pdfinspect/proofs/Inspection.lean` that for unsigned 64-bit
used, charge and cap, admission by `used <= cap && charge <= cap - used`
is equivalent to the natural sum fitting the cap. Prove accepted addition
is exact without wrap and refusal preserves usage. Run Raven Lean prove
and executable boundary examples including zero and maximum. No admits
or added axioms. Compare production counter decisions on the same vectors.
This proves arithmetic only.

Model admission, grant, staging, verification, commit and terminal failure
in Quint. Commit requires a nonempty complete verified batch, sufficient
budget, valid grant and successful exclusive rename. Failure before commit
cannot publish. Reporting failure preserves a commit. Record op and inputs
from init onward. Check the invariant and emit named deterministic ITF
witnesses with seed 12345 for success, equality, overflow, denied grant,
missing file, byte mismatch, collision and late reporting failure.
Replay from a separate importing package through the actual production
decision used by extraction. Compare phase, remaining budget, counts,
permission to rename, committed flag and error at init and every step.
Feed only inputs. Require mismatches at the intended step for separate
mutants accepting overflow, skipping content equality and replacing on
collision. Reject missing witnesses, malformed traces and runner errors.
Replay checks decisions. Real filesystem tests check native effects.

Follow `verify:pdf-outline` in `mise.toml`. Add `verify:pdf-inspection`
and include it in `test` without removing existing checks. Require pinned
tools, proofs, model checks, replay, mutants, memory tests and CLI cases.
Use the package design dependency helper to require pdfcli to import
pdfinspect and pdfinspect to import odin-pdf. Forbid reverse CLI, command,
adapter, AI and Miko dependencies in pdfinspect. Compile a public consumer
and require private helper access to fail for the expected reason.

Use only synthetic offline fixtures. No providers, credentials, network,
GUI, user data or external services. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated
HOME, TMPDIR, TMP and TEMP with separate fixture and output directories.
Clean only that run on exit. Separate binaries, traces and retained logs
under lane-specific `.raven` paths. Keep minimized replay regressions under
tests. Fail on missing prerequisites or incomplete logs.

After approved implementation the verification node runs in the foreground

```sh
git diff --check HEAD
mise run --jobs 1 verify:pdf-inspection ::: test:pdfcli
```

Record each final exit status and complete log path. The coordinator runs
`mise run test` on integrated sources. Preserve independent review and
existing gates. No check result is claimed by this design.

## Implementation record

The design review approved the contract above. This record states what was
written. It claims no passing result. The verification node owns every run.

### Files

* `odin/pdfinspect` holds the typed package. `limits.odin` has the ceilings,
  `admit`, `spend` and the failure codes. `parse.odin` is the token reader.
  `inspect.odin` checks structure and `walk.odin` checks meaning.
  `inflate.odin` is a bounded zlib decoder written for this package.
  `render.odin` writes the JSON lines. `decision.odin` is the publication
  decision. `extract.odin` drives it over the `Fs` table.
  `fs_darwin.odin` is the real table and `native_darwin.odin` asks
  `vendor/odin-pdf` for page count and geometry.
* `odin/pdfcli/inspect.odin` parses the five verbs and maps results to exits.
  `inspect_darwin.odin` is the real host. `process_main` sends the five verbs
  there. Every other argument keeps its old path. The help text gained the
  new usage lines, the new commands and `--output-dir`.
* Proofs and models are `proofs/Inspection.lean` and `publish.qnt`. The replay
  runner is `replay/main.odin`. Python drivers are in `tests`.
* `mise.toml` has `verify:pdf-inspection` and the `test` aggregate lists it.

### Choices the contract left open

* A page carries its own `MediaBox`. Inherited page attributes are refused.
* Name tree keys must not decrease across leaves and must lie inside the
  `Limits` of their leaf. Duplicate names are allowed because keys may repeat.
* Link annotations are accepted only with an in-document `Dest` array.
  Every `A` or `AA` entry is refused.
* A text string without a byte order mark must be printable ASCII. Strings with
  a mark must be strict UTF-16BE. Control characters are refused.
* Every stream in the file is checked and charged once. Each inventory row is
  charged again for its use, and extraction charges its own decode. For this
  reason three 8 MiB attachments exceed the 32 MiB total before the 16 MiB
  published cap can apply. The real CLI therefore shows a `charge` limit for
  them. The published cap is checked by package tests with exact and one-over
  budgets.
* The staged set is checked by reopening every leaf and by listing the staging
  directory. Any entry outside the manifest fails verification.
* The extraction effect table has a `cancelled` hook that tests use. The CLI
  installs no signal handler. A signal ends the process and can leave a private
  staging directory. No crash durability is claimed.
* `PDF_INSPECT_MUTANT` is a build define with default 0. Values 1 to 3 seed the
  overflow, skipped comparison and replaced collision defects that the replay
  must reject. No shipped build sets it.
* Diagnostics have the form `noko: error: MESSAGE (CODE)`. The code is a
  finding or limit name. Usage errors print two lines like the older verbs.

### Unsupported coverage

* No object streams, cross reference streams, incremental updates, hybrid
  files, linearization repair or recovery.
* No encryption of any kind. An `/Encrypt` entry exits 6 before native open.
* Only unfiltered or single parameterless `FlateDecode` streams.
* Only 8 bit `DeviceGray` and `DeviceRGB` images with exact sample length.
* Page resources may hold only `XObject` images and `ProcSet`. Fonts, forms,
  patterns, shadings, outlines, forms of interaction and metadata are refused.
  Existing `info`, `pages`, `text` and `outline` still read such files.
* Files from real producers are therefore often refused. This is intended.
* Native agreement is checked only on macOS through the public odin-pdf API.
  The native library keeps its own CPU and memory use outside these caps.

### Integration notes

* Other routes and the connector registry are untouched. The registry owner
  may list the five verbs with the schemas `noko.pdf.validate/1`,
  `noko.pdf.attachments/1`, `noko.pdf.images/1`,
  `noko.pdf.extract-attachments/1` and `noko.pdf.extract-images/1`.
* `--output-dir` must be an absolute path with no link in any component. On
  macOS temporary paths under `/var` need `realpath` first.
* The `test` aggregate gained `verify:pdf-inspection`. No other task changed.
* Nothing here changes a gitlink, a dependency or a project permission.
