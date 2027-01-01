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
| `profile` | Exact variable order, tool versions for both origins and exact `#meta` literals by lane with held and independently reviewed current samples. Historical Quint and evaluator versions may be null where unrecorded. |
| `builds` | The compiler and pinned version, complete toolchain and three closures per mode for the replay executable and the two native test binaries. Each closure includes both exported dependency categories and a link inventory with the selected linker, SDK alias-to-physical-target map, ordered library search paths, absent candidates, build-slot-relative objects and pinned external link inputs. |
| `rosters` | Distinct qualified names per package and mode, the six ordered guard rows and their source, the pinned probe source and clean fixture, and the 21 ordered probe rows. The latter keep each count operand, exit, refusal site or divergence field, and row when applicable. |
| `transcripts` | Independently reviewed directed and random transcript grammar samples with pinned origin receipts and their immutable formal fingerprint keys. Each sample records the invoked executable, exact argv, physical cwd, environment digest, timeout, numeric zero exit, and separate stream descriptors. |
| `comparisons` | Evidence reviewed before the run. It binds the historical alias ledger, separate grouped obligations, the retained lowering and prestate artifacts, and the origin and independent witness or inspection record for check, safe and each specified refutation. |

A transcript launch's `environmentSha256` hashes the exact environment object
serialized as UTF-8 JSON with keys sorted, compact separators, ASCII escapes
and no trailing LF. Stream descriptors add a length from zero through 16 MiB.
The empty byte sequence has its own required digest. Both complete streams
must be retained by the evidence owner. The shape check is not proof of file
custody, recorded execution, command correctness or transcript validity.

`profile.lanes` supplies one metadata literal per lane for both origins.
There is no exception list. The keys in each literal enumerate the full
required metadata, including nested keys. The reader must check every
trace against the literal by recursive type and value equality. Only the
exact named directed source template from the diagnostic may be expanded,
once at the file's reviewed declaration name. Random uses the model path
literally. The reader must preserve artifact hashes, the existing donor
row and bigint bounds, and exact recursive row equality, including
metadata indices. It must refuse unknown metadata or drift in either
origin, even when the decoded row digests match.

The build inventories describe reviewed inputs before execution. They do
not contain future executable digests or attempt IDs. Require the actual
link and dependency observations to match, including the built objects,
before binding real executable identities to the mode's children.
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
Other paths, pins, transcript samples, metadata values and the incomplete
example roster stand in for evidence. None may be used as a review input.
The tests exercise both policy shapes and refusal cases without opening the
paths in any input. Actual metadata samples, launch records, link inventories,
qualified rosters, custody and formal evidence remain required for later
integration.
