# EPUB in the local document operators

First design for Darwin. One admitted leaf produces one item. Only a successfully
indexed book can be classified as EPUB. Conversion publishes a bounded prefix
only after every spine occurrence succeeds, even when the prefix fills early.

## Boundary

Add https://github.com/tacogips/odin-epub.git to [the submodules](../../.gitmodules)
at `vendor/odin-epub` with gitlink
[`ebb1c48d429057a24e01fb305e3c107126a36e9c`](https://github.com/tacogips/odin-epub/tree/ebb1c48d429057a24e01fb305e3c107126a36e9c).
This is a backwards compatible update of the earlier pin
`629fb4686afa48e00027ef21fee653dc909ba47a`, which remains the historical
evidence for the first design. Cover selection is available in the library at
the current pin. It adds no new CLI, flag, JSON field or disclosure here.
The library offers opt-in lenient chapter reading. Noko passes empty options
and uses strict reading.
Only [anydoc/local](../../odin/anydoc/local/run_darwin.odin) directly imports
the root package. Follow the [in-memory caller](https://github.com/tacogips/odin-epub/blob/ebb1c48d429057a24e01fb305e3c107126a36e9c/tests/epub/noko/main.odin)
from the point where bytes are available. No vendor policy import, file API,
member extraction, raster visits, link resolution outside the book, network,
subprocess, cache or new grant. SQLite remains the selected local catalog
backing. Neither operation opens a database or persists book data.

Append `.Epub` to [Format](../../odin/anydoc/types.odin), reject it in the
pure textual converter and magic check, and add `"epub"` to
[FORMAT_NAMES](../../odin/documentcli/json.odin). Keep [pure detection](../../odin/anydoc/detect.odin)
and its ZIP refusal intact. Update the [parity matrix](../../odin/anydoc/contract.md)
for the local exception. Keep the [catalog](../../odin/connectors/catalog/catalog.odin),
[operator projection](../../odin/operator/operator.odin), [CLI](../../odin/documentcli/cli.odin),
IDs, version, help, flags, JSON shape and exit codes unchanged.

## Dispatch and failure order

1. Preserve batch admission, private directory and leaf checks, no-follow open,
   identity and size checks. Select only an ASCII case-insensitive final
   `.epub` suffix **and** leading `PK 03 04` bytes. Use the same predicate for
   both operations. Otherwise retain existing signature and suffix rules.
   Thus a book renamed to `.txt` or `.zip`, plain text named `.epub`, and
   generic ZIPs remain Unsupported. PDF and RTF signatures retain priority.
2. **Detect, early marker read.** Detect keeps its charged head read of
   H = min(size, 8) (input H, work H, one read attempt per `read`). Only when
   H = 8, the head starts `PK 03 04` and the name has the `.epub` suffix, let
   W = min(size, 58). If W > H, debit input W − H, work W − H and each read
   attempt, then read exactly W − H more bytes on the same descriptor into the
   same 58-byte **stack** buffer (head at `[0:8]`). No heap allocation, no
   probe and no final recheck happen before the marker decision, as for the
   existing head-only Detect. A head shorter than 8 bytes (size < 8) never
   reads further and stays Unsupported at H. Any other head or name keeps the
   exact old charges and result.
3. **Canonical marker.** The predicate runs on the first W bytes and requires
   W = 58, signature `PK 03 04`, general flags `f` with `f & ~0x0800 == 0`
   (UTF-8 bit allowed; encryption, descriptor and every other bit refused),
   method 0 (stored), compressed and inflated sizes both 20, name length 8,
   extra length 0, name `mimetype`, then data `application/epub+zip`. Failure
   is Unsupported, including the existing 64-byte `book.epub` fixture
   (`PK 03 04` plus zeros). This fixed probe narrows the reader's optional MIME
   handling and cannot establish success. Detect and Convert use the same
   predicate. Exact charges for the early cases (single item, no EINTR):

   | Case | Input | Work | Reads | Result |
   | --- | --- | --- | --- | --- |
   | size < 8 or head not `PK 03 04`, any name | H | H | 1 (0 when empty) | old behavior |
   | `PK 03 04`, size = 8, `.epub` | 8 | 8 | 1 | Unsupported |
   | 8 < size < 58, `.epub` | size | size | 2 | Unsupported |
   | size ≥ 58, marker mismatch (incl. flags bit 0 or 3), `.epub` | 58 | 58 | 2 | Unsupported |
   | size ≥ 58, marker ok, Detect continues | 58 | 58 | 2 | see step 4 |

   The first row is not a candidate (a candidate has a full 8-byte head that
   starts `PK 03 04` and the `.epub` suffix): it keeps the ordinary final
   descriptor recheck before it is classified, with no EOF probe. The second to
   fourth rows end at the marker decision: no EOF probe and no final recheck.
   The descriptor is then closed once, as for every item; a failed close turns
   a successful item into Io and leaves a refused one as it was.

   The final recheck readmits the file, so permission bits need not be equal:
   0600 changed to 0400 qualifies, 0644 is Denied. Growth past a cap is Limit
   before sizes are compared; any other size change is Io, and so is a byte
   found by the EOF probe.

   Old vectors keep every result. Only a `PK 03 04` head with `.epub` suffix
   changes charges (the 64-byte fixture moves from 8 to 58 input and work); it is
   the single recorded exception and its new totals are asserted explicitly.
   On a marker pass Detect reserves input size − 58 more, allocates `size`
   bytes from the run allocator, copies the 58 stack bytes, reads the rest,
   then performs the existing EOF probe read and final descriptor recheck
   against the pre-reservation budget. Every attempt, retry and the probe is
   charged. Never reopen. Total input on success is `size`. Convert keeps its
   full reservation, read, probe and recheck first, then debits work W once and
   applies the same predicate to `input[0:58]`, so a mismatch costs full input,
   W work, 2 reads and returns Unsupported. Report full size on success.
4. Debit the open price (resource contract), then call
   `epub.open_bytes(&book, input, "book.epub", {}, bounded_allocator)`.
   Require success and positive `epub.count(&book)`. Detect ends here with
   no Markdown and never debits the import price. It checks the archive index,
   controls and spine under the reader's rules. A corrupt ordinary chapter can
   still classify successfully. Convert refuses more than 1,024 occurrences,
   debits the import price, then calls `import_all` once on this cold book.
   Require a successful summary with page, path and title counts all equal to
   the saved count. Never retry as text or infer success from a partial summary.
5. Preserve host failures. Map the reader exactly as it exposes errors at the
   pin. Its `Unsupported` code exists in the enum but no production path in the
   root package returns it, and the host adds none. Encrypted members,
   descriptor-only features, bad flags or methods fail the central record check
   and surface as `Corrupt` (phase Directory), so they map to Malformed with
   every other `Corrupt` and `Markup`. Do not reimplement ZIP parsing to
   detect encryption. Unsupported arises only from dispatch and the marker
   above (an encrypted *first* member fails the marker; encrypted later members
   reach the reader). Map reader Limit and Exhausted to Limit, Out_Of_Memory to
   Allocation unless the allocator recorded a cap refusal (Limit). Map every
   other reader code (Unsafe_Path, Invalid_Spine, Invalid, Busy, Stale_Record,
   Cancelled and any `Unsupported` should a later pin return one) and invalid
   UTF-8 to Malformed. All-empty page text gives Missing_Text. Return only the
   closed failure, without partial content, paths or diagnostics.
   Keep Stop, Continue and between-item cancellation unchanged.

## Resource contract

Use checked u64 debits before each stage (`n <= cap - used` after checking
used). Never refund successful charges. Keep existing input, read, output
and PDF page accounting separate. Proposed work units are conservative stage
prices, independent of timing and compression ratio.

- **Work budget (admission prices).** The batch work cap stays 1,024,000,000
  and every debit still fails the item with Limit when it does not fit. Let
  S be the archive size (compressed bytes), K = 32 the preflight inflation
  scale and occ = `epub.count`. Charges in order, all checked u64, never
  refunded:

  | Stage | Units |
  | --- | --- |
  | Detect head and marker | W = min(S, 58) in total (step 2) |
  | Open (both operations) | 4·S + min(48 MiB, K·S) |
  | Import (Convert, after open) | min(128 MiB, K·S + 4096·occ) |
  | Page validation (Convert) | each page's full byte length |
  | Page write (Convert) | each byte written including separators |

  4·S covers snapshot copy, SHA-256 and directory walk. `min(48 MiB, K·S)`
  prices the three control members (container, OPF, NAV or NCX, 16 MiB each
  at most) scaled by compressed size. The import price scales with S and adds
  4096 per occurrence for repeats, capped at the 128 MiB summed-spine limit.
  More than 1,024 occurrences is refused as Limit before any import debit.
  The API exposes no per-member preflight, and these prices neither measure
  CPU nor bound inflation by themselves.
- **Fit requirement.** Ten books of S ≤ 1,000,000 bytes, ≤ 1,024 occurrences
  and ≤ 500,000 page bytes each cost at most 36,000,000 + 36,194,304 + 58 +
  1,000,000 = 73,194,362 units per book, so ten fit one default batch
  (731,943,620 ≤ 1,024,000,000). Larger books are priced out by design:
  at S = 4,000,000 one book costs about 200 million units.
- **Actual work versus physical caps.** The work budget is an admission price
  and cannot see inflation the API does not expose. A small high-ratio book
  can be priced cheaply yet inflate up to the reader's own physical limits,
  which hold independently of work: 16 MiB per member, 20 MiB compressed per
  member, 128 MiB summed spine bytes, 8 MiB per chapter, 8,192 spine rows, the
  256 MiB archive and the 384 MiB heap ceiling. These caps, not the price,
  bound a hostile book's real cost per item, and the document count caps the
  batch. Only page validation and writing are charged from actual bytes.
- Enforce the [pinned limits](https://github.com/tacogips/odin-epub/blob/ebb1c48d429057a24e01fb305e3c107126a36e9c/limits.odin)
  including 16 MiB inflated per member, 8,192 spine rows at open, 128 MiB
  summed inflated spine bytes counting repeats, and 8 MiB text **per chapter**.
  [Full import](https://github.com/tacogips/odin-epub/blob/ebb1c48d429057a24e01fb305e3c107126a36e9c/import_all.odin)
  retains copied pages and metadata up to its 256 MiB summary budget even
  with a visitor. Wrap the run allocator with a 384 MiB per-item live heap
  ceiling for all reader allocations including snapshot, index, scratch,
  summary and simultaneous old/new resize storage. Check before forwarding,
  preserve old storage on refusal and track frees. Verify allocator coverage
  at the pin. Outside this cap retain only the existing input buffer, batch
  slots and fixed arena during processing. No joined string or per-page list.
  The allocator takes its cap as a constructor argument that production
  always passes as the 384 MiB constant. No global, build flag, environment
  switch or test-only hook exists in production, so tests exercise the same
  code with a different argument.
- Keep Book and Summary at stable addresses. Destroy even an empty summary,
  close then destroy every successfully opened book, then release input.
  Keep allocator state live through cleanup. Only arena slices escape.
- For Convert require nonzero `output_allowance` before import. Walk
  `summary_view.pages` in spine order including repeats. Charge each page's
  full byte length as work before strict UTF-8 validation, including omitted
  tails. The reader already yields valid UTF-8, so this check is a defense in
  depth. Skip empty strings. Join remaining page bytes unchanged with two LF
  bytes, without added titles, paths or final newline. Charge work for every
  byte written including separators before copying. Work exhausted at any
  later page, after a prefix has been written, fails the item with Limit,
  rolls back its Markdown and keeps the arena high-water mark charged. Use the longest complete
  scalar prefix fitting the allowance, stop writing at the first omission,
  and set truncated exactly on omission. Exact fit succeeds without truncation.
  Charge the arena high-water mark once even on later failure. Return only
  untrusted Markdown on success.

## Acceptance gates for implementation

- Extend [fixtures](../../tests/anydoc/fixtures.py) and the [public consumer](../../tests/anydoc/consumer/main.odin)
  with deterministic local ZIPs (fixed timestamps, stored MIME, stored/deflated
  bodies, NAV/NCX, Japanese paths). Put B before A in the archive, use spine
  A/B/A and single paragraphs `春` and `海`. Assert exactly
  `春\n\n海\n\n春` (13 bytes), 6-byte allowance → `春\n\n`, 2 → empty,
  both truncated. Check exact usage and one-unit-short budgets at every
  stage, repeated rows at and over both count and inflated limits, high
  expansion, cap refusal, allocator failure at each allocation and zero leaks.
- Keep all old vectors in [cases.txt](../../tests/anydoc/cases.txt), whose
  single default-limit Continue batch gains only small valid books whose
  summed work fits. Put stress cases (limit edges, one-unit-short work,
  repeats, expansion, ten-book fit batch, work exhaustion after a page prefix)
  in a new `tests/anydoc/stress_cases.txt`, each run as its own batch with
  explicit limits. Add mixed-case suffix, renamed book, spoofed MIME,
  flags 0x0001, 0x0008 and 0x0800 first members, 8 and 57 byte `PK` files,
  broken OPF/spine, traversal, encryption in a later member (Malformed, never
  Unsupported), bad chapter CRC and invalid UTF-8 after a full prefix, empty
  book text, symlink and read races. Assert the exact early-case charges of
  step 3, cold detection versus failed import, rollback charges, mixed batch
  order, Stop suffix untouched, Continue and cancellation.
- Add in-package unit tests (`@(test)` in `_test.odin` files of
  `anydoc/local`, no production seam): the page writer called directly with
  synthetic invalid UTF-8 pages (the real reader cannot produce them), and the
  bounded allocator built with a tiny cap (for example 4 KiB) refusing a
  heap request that fits the system but not the cap, with the old storage
  preserved on a refused resize, frees tracked, and no leak.
- Extend the [real CLI oracle](../../tests/documentcli/cli_oracle.py) to run
  `noko document detect --authorize-read --directory "$DIR" --file 春.epub`
  and `noko document convert --authorize-read --directory "$DIR" --file 春.epub`.
  Compare exact v1 JSON, usage, empty stderr and exit 0. Exercise a longer
  book with `--max-output-kib 1`, item failure exit 1 and missing authorization
  exit 2. Assert no leaked names or parser messages.
- In [anydoc checks](../../tests/anydoc/check.py) and [operator checks](../../tests/documentcli/check.py)
  verify the gitlink and checkout, require EPUB transitively for local,
  local consumer, documentcli and noko, forbid it for pure anydoc, its replay,
  catalog, operator and catalog consumer. Preserve existing PDF and isolation
  gates. Extend [Lean](../../odin/anydoc/proofs/Anydoc.lean) vectors for split
  reservations, occurrence pricing and bounded output if new arithmetic is
  introduced. The price table above is the single source: Lean vectors and
  the independent Python checker each encode it from this document, never from
  Odin constants, and production Odin is compared with both, so proof and
  verification remain independent and any workflow role can run them without
  edits. Replay unchanged [batch](../../odin/anydoc/model.qnt) and
  [CLI](../../odin/documentcli/model.qnt) Quint transitions. Neither proves
  ZIP parsing, native allocation or Unicode correctness. Require complete
  passing logs for `mise run verify:anydoc` and `mise run verify:document-operator`
  including prior negative controls.
