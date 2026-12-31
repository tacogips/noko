# Companion manifest.v1 byte decoder

Design for review under igap66, `gap-product-parity66.json`,
`independentNext[0]`. The invariant is that decoding succeeds exactly for
one complete sentence of the grammar below. Every successful field describes
the supplied bytes. Every failure returns a zero manifest and one stable
error. Equal bytes give equal field values and status regardless of address,
platform, installed files, trust or prior calls. Success conveys no authority.

## Why this part can stand alone

[Standalone companions, steps 1–3](standalone-companions.md#execution-slices-and-proof-boundaries)
grouped decoding with later work, as did report 63. The separation depends
on keeping the following boundaries intact.

1. Step 1 supplies the independent [fixture oracle](../../tests/standalone_companions/oracle.md),
   including all three literal manifests, `fixture_oracle.py` and
   `test_fixture_oracle.py`. The decoder depends on that frozen format and
   review of the choices below. It takes no attempt, destination, observation
   or event. It cannot establish staged verification or take any publication
   transition. The failed publication gate still blocks the transaction.
2. Step 2 governs launch. A role below is a label implied by a row. There
   is no selected guest, operation, grant, signal, dispatch or disclosure.
   [Historical launch evidence](native-integration-observations.md#L237)
   remains separate. Neither machine supplies an input to this function.
3. Of step 3, only byte decoding and its own external consumer are separable.
   Comparing a token with a grammar literal needs no trusted observation.
   Comparing the result with a pin, build, policy, signer, file, actual tree
   or other evidence would cross that boundary. Stop there. Matching,
   production transitions and their independent replay remain gated by the
   applicable reviewed models before dependent work. Keep inspection and
   installer after those transitions, then producer, host/storage, voice,
   Apple and installed journeys in the approved order.

No IO, signature handling, trust decision, installation, publication,
recovery, authority, launch, engine or scheduling change belongs here.
Leave ordinary discovery, staging, the two-binary formula and eight-member
desktop bundle untouched. No parser result is evidence for either machine.

## Public contract

Use one portable package `odin/companion`. Proposed Odin declarations and
procedure signature follow. The string argument is a counted byte view,
including arbitrary invalid bytes. There is no text transcoding.

```odin
MAX_MANIFEST_BYTES :: 65536
MAX_SIGNATURE_BYTES :: 128
Selection :: enum u8 { Invalid, Voice, Apple, Both }
Kind :: enum u8 { Invalid, Dir, File, Exe }
Role :: enum u8 { None, Host, Storage, Voice, Apple }
Member :: struct {
    path: string,
    kind: Kind,
    role: Role,
    mode: u16,
    length: u64,
    sha256, signing_id, cdhash: string,
}
Manifest :: struct {
    raw, version, commit, build_sha256, target, floor, team: string,
    selection: Selection,
    protocol: u8,
    count: int,
    members: [14]Member,
}
Decode_Status :: enum u8 {
    Unset, Too_Large, Encoding, Framing, Magic, Columns,
    Version, Commit, Build, Target, Floor, Team, Set, Protocol,
    Missing, Path, Kind, Mode, Length, Digest, Signing_ID, CDHash,
    Trailing, Decoded,
}
decode_manifest :: proc(raw: string) -> (Manifest, Decode_Status)
```

Only `.Decoded` means syntactic success. Never return `.Unset`. Build one
zero-initialized local value and return it once after exact exhaustion.
Index only `members[0:count]`, leaving the tail zero. Mode is the numeric
octal value, protocol the number 1. Preserve original token bytes in all
string fields, including literal `-` for inapplicable values. Preserve the
entire input including final LF in `raw`. No partial fields, error string,
input echo or diagnostic allocation on failure.

The caller owns the backing bytes. Document that all returned strings,
including those in copies, borrow that same immutable storage until the
last use. Keep it alive and unchanged throughout. End every borrow before
reuse, growth, arena reset, release or mutation through any alias. A caller
needing longer retention must own stable bytes before decoding or copy
the full input and decode again before the original expires. No pointers
into locals, temporary storage, allocator, destroy operation, mutable global,
thread, callback or retained state. Use checked byte indexing, fixed local
field slots and a private constant layout. Keep helpers private. Production
needs no imports. Follow the fixed layout precedent in
`odin/desktopdelivery/bundle.odin` without importing its roles or accepting
its extended desktop versions. Mirror the short CLI predicate locally to
avoid pulling packaging and configtoml into the decoder.

## Grammar and first error

Apply the following order even for multiple faults. Each stage stops at
its first error. The size and encoding checks cover the whole input before
record inspection. All subsequent record checks run in wire order.

1. Check byte length before indexing, scanning or allocating. Above 65,536
   including delimiters gives `.Too_Large`. Exactly 65,536 enters the other
   checks. Empty gives `.Framing`.
2. Only LF (0x0a) and bytes 0x20 through 0x7e are allowed. Otherwise return
   `.Encoding`, including CR, TAB, NUL, DEL, BOM and non-ASCII. A missing
   final LF gives `.Framing`.
3. Each expected record consumes through one LF. An absent magic or header,
   empty record, leading or trailing space or consecutive spaces gives
   `.Framing`. Use exactly one ASCII space between nonempty tokens. No
   trimming, quoting, escaping, comments, folding or normalization. Compare
   the first record body as a whole with `noko.companions.v1` or return
   `.Magic`. For header and member records check framing then arity before
   fields. Wrong arity gives `.Columns`, including an excess token before
   it can exceed local storage.
4. Check the eight header fields left to right, then each required member
   as below. EOF instead of a required member gives `.Missing`. A skipped
   row followed by another path fails at that path. After the last required
   LF any remaining byte gives `.Trailing` (including another LF), subject
   to the global checks above. Never accept a prefix.

| Header field and error | Complete token |
| --- | --- |
| Version | Exactly three decimal components joined by two literal dots, 5–29 bytes |
| Commit | 40 lowercase hex digits |
| Build | Frozen build-input SHA-256, 64 lowercase hex digits |
| Target | `darwin-arm64` |
| Floor | Two decimal components major.minor, 3–19 bytes |
| Team | Exactly ten ASCII uppercase letters or digits in any combination |
| Set | `voice`, `apple` or `both`, mapped to the corresponding Selection |
| Protocol | `1` |

A component is `0` or `[1-9][0-9]{0,8}`. This is the complete release
rule of `odin/packaging/catalog.odin` lines 99–125. Reject prefixes,
prerelease and build suffixes. For the previously open floor bound use
the same component rule twice. Freeze team syntax as `[A-Z0-9]{10}`
(including `FIXTURE001`). These choices limit syntax only. No minimum
supported value or approved team is inferred. Hex always means
`[0-9a-f]` per byte, with no prefix. No fixture version, hash, length or
team becomes a production expectation.

### Member records

Exactly seven fields in this order. Check each field completely before
the next. Return its named status on any violation.

| Error | Requirement |
| --- | --- |
| Path | Exact next path of the selected subsequence below |
| Kind | Exact listed lowercase kind |
| Mode | Exact listed four ASCII octal digits, including the leading zero |
| Length | Directory literal `0`, otherwise canonical unsigned decimal u64 |
| Digest | Directory `-`, otherwise 64 lowercase hex digits |
| Signing_ID | Exact listed executable ID, otherwise `-` |
| CDHash | Executable arm64 CDHash of 40 lowercase hex digits, otherwise `-` |

Unsigned length is `0` or `[1-9][0-9]{0,19}` through
`18446744073709551615` inclusive. Zero is syntactically possible for
files and executables. Reject signs, separators, padding, suffixes and
overflow. Check the digit and `value <= (max(u64) - digit) / 10` before
multiply and add in u64. Never narrow lengths, sum them, allocate by them
or compare them to content. Check all cursor advances against remaining
bytes and counts against capacity before use. Keep bounds checks enabled.

Read the table top to bottom. Include every common row, A for apple or
both and V for voice or both. This gives exactly 7, 10 and 14 members for
voice, apple and both respectively. Role is derived, never an eighth token.
Each executable ID is a closed literal for its path (1–255 ASCII bytes,
dot-separated nonempty alphanumeric or hyphen components, exact spelling
below further restricts this bound). No alternate identifier passes.
The Apple identity occurs on the executable only.

| Include | Path | Kind | Mode | Role | Signing ID |
| --- | --- | --- | --- | --- | --- |
| common | bin | dir | 0700 | None | - |
| A | bin/NokoAppleNotifier.app | dir | 0755 | None | - |
| A | bin/NokoAppleNotifier.app/Contents | dir | 0755 | None | - |
| A | bin/NokoAppleNotifier.app/Contents/Info.plist | file | 0644 | None | - |
| A | bin/NokoAppleNotifier.app/Contents/MacOS | dir | 0755 | None | - |
| A | bin/NokoAppleNotifier.app/Contents/MacOS/NokoAppleNotifier | exe | 0755 | Apple | com.tacogips.noko-apple.notifier |
| A | bin/NokoAppleNotifier.app/Contents/_CodeSignature | dir | 0755 | None | - |
| A | bin/NokoAppleNotifier.app/Contents/_CodeSignature/CodeResources | file | 0644 | None | - |
| common | bin/noko | exe | 0755 | Host | com.tacogips.noko |
| common | bin/noko-storage | exe | 0755 | Storage | com.tacogips.noko.storage |
| V | libexec | dir | 0700 | None | - |
| V | libexec/noko | dir | 0700 | None | - |
| V | libexec/noko/noko-voice-capture | exe | 0755 | Voice | dev.noko.voice-capture |
| V | libexec/noko/noko-voice-capture.sha256 | file | 0600 | None | - |

The table is strictly increasing in unsigned byte order on relative paths.
Exact positional equality enforces order, uniqueness, implied directories
and completeness without sorting input. Reject aliases, traversal, omitted
or extra roles, prefix root, payload wrapper, installer, both metadata files
and a manifest self-digest. A sidecar row describes a file like any other.

`manifest.sig` has its own 128-byte inclusive ceiling, outside the 64 KiB
budget. Expose only the constant. No second argument, combined buffer,
signature parser or verdict. Preserve later independent presence, size,
single DER object, no trailing bytes and authentication requirements over
the original complete manifest. A short or empty blob gains no validity
from a size ceiling.

## Acceptance to collect later

Use a separate Odin importer under `tests/standalone_companions/decoder`
calling only the public production API. Keep file loading in the harness.
Keep the frozen Python oracle independent of the decoder and producer.
Require its existing self-tests unchanged. Feed unmodified
`oracle-voice.manifest.v1`, `oracle-apple.manifest.v1` and
`oracle-both.manifest.v1` directly. Compare every field and raw span,
count, order, role, absent token and zero tail with independent literal
expectations. Include the three distinct build and host digests. Never
generate the production table from the oracle or expectations from output.

For every set require every applicable `MANIFEST_EDITS` case plus
`set_unknown`, `set_membership_mismatch`, `unsorted_members` and
`missing_final_lf`. Freeze expected statuses independently from the
precedence above. Require zero result and unchanged input on every error.
In particular the oracle's missing, duplicate and extra bin-position
edits give Path, blank line gives Framing, tab and CRLF give Encoding.
Add final row omission and duplication, all truncations, suffixes, swapped
IDs, file signing fields, absent markers in required fields, wrong widths,
case, delimiters and multi-fault precedence. Include 65,535/65,536/65,537
bytes with otherwise invalid framing to distinguish the size check.
Assert the separate 128 constant and retain the 129-byte offline control
for its own later gate.

Exercise zero, nine and ten digits per version/floor component, maximum
and overflowing u64, short/long teams, punctuation, valid alternate teams,
versions, lengths and lowercase hash changes. A well-formed changed digest
must still decode. Keep all offline authentication and observed role
controls at their original boundaries. Repeat success/failure/success with
independent live buffers, compare borrowed addresses and lengths within
each owner and retain the first view through the next call. Never read an
expired view. Check allocation-free behavior and private helper visibility.

Coordinator to record source and dependency inventories before and after,
external import direction, package and importer checks with nil-deref,
uninitialized and atomic vetting, fatal bad-memory tests, safety, packages
and check-modes. Use normal `-o:none` checks. Preserve all standalone
acceptance, mutation, integration, final suite and release gates. Record
checked revision, inputs, flags, expected and actual status, terminal exit
and complete log path for each check. Require independent review of that
revision. No execution or passing evidence is claimed here.

## Outstanding proof boundaries

A bounded scan with checked conversions has no persistent transition,
new exact algorithm or proof claim. Ordinary grammar tests suffice for
this increment. A genuinely new state machine needs reviewed Quint
invariants, simulation, exhaustive checking, negative controls and
separate production replay. A new exact algorithm needs its Lean theorem
and proof before implementation. Neither addition is proposed.

Retain the [cleanup counterexample](companion-cleanup-counterexample.md)
at `331e1ea9`, ordinary publication step exit 1 in four states. State 3
recorded absent instead of partial in event.input. Preserve the reviewed
projection diagnostic at `72b35029` and original logs per incoming
`formal-projection-results-reviewed.json`. Ordinary diagnostic step failed
in two states. Hygienic success cannot replace it. Keep all six diagnostic
checks including Rust check, ten directed runs, 64 two-step simulations,
both Veil variants and the bad-absent refutation. Require identical-input
old/new comparison with retained differences. Historical publication and
diagnostic sources are separate from this production tree.

Leave exhaustive ordinary `safe` with exclusive, completeAtPublish,
preservePrior, successRequiresDurability, outcomes, recoveryRequiresAbsence
and cleanupPreservesUnowned open. Retain stepReplace, stepEarlySuccess,
stepSkipVerification, stepIgnoreBinding, stepCleanupAfterUncertainRename
and stepCleanupAfterCreatorCrash Rust-first refutations, every original
bound, witness and simulation, and separate current external replay.
Keep all launch obligations, directed runs, simulation, exhaustive verdict,
14 negative controls and replay independently required. Neither diagnostic
approval nor decoder acceptance resolves any of these gates.
