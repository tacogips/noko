# Ordinary image replay review inputs, version 1 draft

This draft implements step 1 of the approved dispatch plan review and follows
[the replay integration design](../../../docs/migration/desktop-image-replay-integration.md).
The executable schema in `review_schema_v1.py` checks shapes and consistency
of already-decoded documents. The current diagnostic and entry point have
no dependency on it. Independent review must precede the reader.

## Encoding and index

Each input is a UTF-8 JSON object. The reader must reject duplicate keys at
every depth, including duplicates introduced by JSON escapes, and reject
floats, exponent notation, nonfinite values and noncanonical integers such
as negative zero. Integer tokens use decimal notation and fit signed 64-bit
before the field-specific bounds apply. Booleans and integers are distinct.
The fixture decoder demonstrates these rules. The future reader must also
bound input bytes and nesting before using any decoded record.

The index has exactly `version`, `revision`, `raven`, `modes`, `diagnostic`,
`profile`, `builds`, `rosters`, `transcripts` and `comparisons`. Version
is integer 1. The two revisions are full lowercase 40-character commits.
`modes` matches the ordered policy from `check_modes` exactly. Each of the
six subordinate references has exactly `path` and `sha256`. Paths are
canonical absolute POSIX spellings with no empty, dot or dot-dot component.
Digests are 64 lowercase hexadecimal digits. The reader must enforce
physical canonical paths, validate independently pinned raw bytes, and
keep their identities through closure. The schema checks lexical spelling
and rejects conflicting pins. Each subordinate repeats version and revision.
All but the existing diagnostic also repeat the one Raven gitlink commit.

## Subordinates

| Record | Review inputs |
| --- | --- |
| `diagnostic` | The existing ten fields and exact seven decoder texts. It binds the archive, custody and frozen vector. The reader must still use `load_review` and preserve the existing diagnostic checks. |
| `profile` | Exact variable order, tool versions for both origins, stable `#meta` literals by lane, and distinct held and independently reviewed current samples. The closed generated slots require authenticated sample values for both origins. Historical Quint and evaluator versions may be null where unrecorded. |
| `builds` | The compiler and pinned version, complete toolchain and three closures per mode for the replay executable and the two native test binaries. Each closure includes both exported dependency categories and a link inventory with the selected linker, SDK alias-to-physical-target map, ordered library search paths, absent candidates, build-slot-relative objects and pinned external link inputs. |
| `rosters` | Distinct qualified names per package and mode, the six ordered guard rows and their source, the pinned probe source and clean fixture, and the 21 ordered probe rows. The latter keep each count operand, exit, refusal site or divergence field, and row when applicable. |
| `transcripts` | Independently reviewed directed and random transcript grammar samples with pinned origin receipts and their immutable formal fingerprint keys. Each sample binds the `formal.py` wrapper invocation with its invoked interpreter, exact argv, physical cwd, environment digest, inner attempt limit, numeric zero exit and separate wrapper stream descriptors. |
| `comparisons` | Evidence reviewed before the run. It binds the historical alias ledger, separate grouped obligations, the retained lowering and prestate artifacts, and the origin and independent witness or inspection record for check, safe and each specified refutation. |

The sample's `origin` pins the direct receipt for the wrapper call recorded by
`formal_origin.wrapper_call()`. Its `launch.argv` records the absolute
interpreter, `-B`, the absolute `scripts/migration/formal.py` path under the
invocation cwd, `--reason` and the recorded invocation token, then the exact
lane command. The command tail begins with literal `quint` and contains
every planned flag and value, including the physical output operand with
the lane's original template basename. The reader must compare the actual
argv and output destination with the receipt invocation and compare the
complete recipe with `formal_plan()` after substituting the physical output
operand. It must also check the receipt's origin key and version 3
fingerprint, including the normalized recipe and stream mode. The checked
wrapper streams are the separately captured `stdout.log` and `stderr.log`.
The inner attempt uses the store's merged `output.log`. Preserve that log
and the original attempts and reuse history. Validate the wrapper's
forwarding against the receipt and check the transcript grammar against
the authenticated attempt.

Capture the physical cwd passed by the caller and the digest of the exact
environment passed to the wrapper at invocation, in separately retained
evidence tied to the same original invocation and receipt. Neither field
can be recovered from the saved invocation object alone. Compute
`environmentSha256` over the UTF-8 JSON environment object with keys sorted,
compact separators, ASCII escapes and no trailing LF. Read
`attemptTimeoutSeconds` from the inner attempt's pinned formal fingerprint.
These commands use the 180-second default. The wrapper call itself has no
separate deadline field in its invocation record. Require original capture
and reject missing or mismatched fields. Stream descriptors add a length
from zero through 16 MiB. The empty byte sequence has its own required digest.

Each lane has exactly `metadata`, `generated`, `heldSample` and
`currentSample`. The union of the keys in `metadata` and `generated`
is the exact required key set of the top-level `#meta`, and the two
sets must be disjoint. For each stable literal, require recursive type
and value equality, including nested keys. Only the exact named directed
source template from the diagnostic may be expanded, once at the file's
reviewed declaration name. Random uses the model path literally.

Begin with an empty `generated` object. A reviewed slot can name only one
of the two exact top-level paths `#meta.timestamp` or `#meta.description`.
Its value has exactly `held` and `current`, the exact observed values in
that lane's two pinned samples. The grammar and bounds are fixed in
`review_schema_v1.py`. A timestamp is a canonical JSON integer from 1
through 8,640,000,000,000,000 inclusive, the positive JavaScript date range
in milliseconds. A description is an ASCII string of at most 128 characters.
It matches `Created by Quint on Ddd Mmm DD YYYY HH:MM:SS GMT±HHMM (zone)`
in full, with literal spacing, enumerated English weekday and month
abbreviations, day 01–31, four decimal year digits, hours 00–23, minutes and
seconds 00–59, a signed numeric offset with hours 00–23 and minutes 00–59,
and a nonempty printable ASCII zone without parentheses.

Before enabling any slot, require independent review of the exact paths,
values, presence, types, grammar and bounds against authenticated samples
from both origins and the pinned tool versions. Authenticate each held
sample through its lane and position in the frozen vector under archive
custody. Authenticate each reviewed current sample through its lane and
position in a pinned product and direct origin receipt for the reviewed
production. Require distinct physical sample files and verify the declared
sample values against their bytes. Retain the independently pinned profile
and review. Synthetic samples grant no authority to enable a slot on live
input.

For every comparison position, verify the raw hash for each origin
against its own independent file descriptor before using decoded metadata.
The held pin comes from the vector and the current pin from the actual
production origin and product descriptor. A valid generated value cannot
replace those pins or authorize changes to a same-origin file. For enabled
slots require presence and the exact grammar and bounds at every position,
including when values differ within a lane. Retain original metadata and
record every admitted cross-origin delta with the lane, position, path,
both origin identities and both exact values. Reject unknown fields,
missing fields and literal drift even with matching row digests. Preserve
the donor byte, row and bigint bounds, the decoded digests and exact
recursive row equality, including metadata indices.

The build inventories describe reviewed inputs before execution. They do
not contain future executable digests or attempt IDs. Require the actual
link and dependency observations to match, including the built objects,
before binding real executable identities to the mode's children.
The draft checks required package sources in each mode. In particular,
`desktopimageTests` needs the pinned `odin/desktopimage/mutants_test.odin`
and its package sources, and `replayTests` needs
`tests/desktop_image/replay/replay_test.odin` and the replay package
sources. The reader must anchor them at the physical reviewed checkout,
check all expected package sources, compare both exported dependency sets
and digests with each actual build, and reject incomplete or mixed
closures. Keep test-only imports out of the runtime closure.
The owner still has to compare actual test output with full qualified
rosters, verify all six guard cases and check all 21 split-stream probe
results against the existing raw output rules. Count operands such as
`"04"` are deliberately invalid child arguments, represented as strings.

The fresh corpus comparison digest belongs to the future run aggregate.
A historical or prior-current artifact in this index is not a fresh
comparison, alias result, native result or formal verdict.

## Synthetic fixture and review

`fixtures/review-v1-synthetic.json` packages an example index and six
subordinates for unit tests. The envelope is fixture-only. Its top-level
subordinate pins hash each example object serialized as compact sorted JSON.
The directed lane exercises an empty generated object and exact metadata.
The random lane illustrates both generated slots using synthetic sample
values and byte pins over metadata examples with placeholder rows. The
tests exercise both policy shapes, allowed pinned differences across and
within origins, and refusals for unreviewed drift or a changed file at a
pinned position. They open no path named by the fixture. The synthetic
launch records, inventories and incomplete roster are examples only.
Actual metadata samples, launch records, link inventories, qualified
rosters, custody and formal evidence remain required. Independent review
of this revision precedes the reader and comparator. The full owner entry
continues to refuse pending the separately reviewed closed stage.
