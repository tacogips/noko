# Anydoc local connector: contract and parity matrix

Scope: local detection and conversion of CSV, text, Markdown, RTF, PDF text, EPUB and Office
documents into untrusted Markdown, from direct children of one operator-lent directory. The connector
catalog entry and the Noko CLI wiring are a separate integration.

## Packages

| Package | Role | Imports |
| --- | --- | --- |
| `odin/anydoc` | Values, admission, detection, converters, sink, charging, `advance` | `base:runtime`, `core:unicode/utf8` only |
| `odin/anydoc/local` | Darwin run: descriptor I/O, PDF through pinned `vendor/odin-pdf`, EPUB through pinned `vendor/odin-epub` (the only importer) | `odin/anydoc`, `odin/anydoc/office`, `core:sys/posix`, `vendor/odin-pdf`, `vendor/odin-epub` |
| `odin/anydoc/office` | Pure text extraction from Office, OpenDocument, Word 97 and PowerPoint 97 bytes: bounded ZIP, XML and compound file readers | `odin/anydoc`, `base:runtime`, `core:compress`, `core:compress/deflate`, `core:hash`, `core:io`, `core:slice`, `core:unicode/utf8` |
| `tests/anydoc` | Clean consumer, fixtures, goldens, negative controls, `check.py` | public API only |

## Authority

The host lends one directory descriptor opened without following links, with exclusive
custody, no permissive ACLs, no concurrent writers or device creation. The request has no
root and no path. Each leaf is resolved relative to the descriptor.

Order of decisions: grant present with read permission, operation, policy, overrides,
limits, count, every name, duplicates (the whole batch is rejected before any `stat`);
then directory owner, type and mode; then per item `fstatat` without following links,
`openat` with `O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, `fstat` on the descriptor, identity and
size comparison, bounded reads on that descriptor only, a final `fstat` with the same
admission, and one close of the descriptor.

What is read and rechecked depends on the item:

| Item | Reads | After the reads |
| --- | --- | --- |
| Detect, every item that is not an EPUB candidate (a full 8-byte head starting `PK 03 04` and the `.epub` suffix) | the head, at most 8 bytes (none of an empty file); no EOF probe | final `fstat`, then classification |
| Detect, EPUB candidate, marker short or wrong | the first min(size, 58) bytes | nothing: `Unsupported`, without a final `fstat` |
| Detect, EPUB candidate with a matching marker | the whole file, then one probe that must return EOF | final `fstat` |
| Convert, every format | the whole file, then one probe that must return EOF | final `fstat` |

The final `fstat` repeats the admission and requires the opened device, inode and size.
It does not require equal permission bits: the file must still be owner-readable with no
group or other bits, so a change from 0600 to 0400 still qualifies and a change to 0644
is `Denied`. Growth past a size cap is `Limit`, found before the sizes are compared; any
other file that grew or shrank is `Io`, as is a byte found by the EOF probe. A held descriptor with no name left was
replaced or removed after the open and fails as `Io`; more than one name is `Denied`.
A refusal is never converted. The descriptor is closed once and the close is not retried.
If it fails, an item that had succeeded is `Io` with no format and no Markdown; a failed
item keeps its failure, and every debit stays. Names are 1 to 255 bytes of
strict UTF-8 with no `/`, `:`, controls (NUL included) or dot entries, and must be distinct.
Overrides (converter, URL, provider, environment, shell) and unknown tags reject the
batch. Nothing reads the working directory, configuration, environment, shell or network.

Not promised: a snapshot against a hostile writer running as the same user, and
modification-time checks (the recheck compares device, inode, size, link count, owner and
permissions, not mtime). Both stay in the open list.

## Limits

Per item (default / ceiling): documents 10 / 50, input 25,000,000 / 256,000,000, Markdown
1,000,000 / 8,000,000. Batch: input 256,000,000, output 8,000,000, work 1,024,000,000
units, 16,384 read attempts, 1,000 PDF pages; all lowerable, never raisable. Every debit
checks `n > cap - used` first. Input is reserved before reading and stays charged on
failure; emitted bytes stay charged on rollback; a work or read debit that does not fit
fails the item with `Limit`. A worksheet gap costs one work unit per tab written, plus one for the
first tab that does not fit; a gap after lost output costs nothing. One output arena is allocated up front and never grows.

## Result ownership

`Batch` owns `items` and the output arena. `markdown` slices borrow the arena. One
`batch_release` with the recorded allocator frees both; copies borrow. Initial allocation
failure returns a zero, releasable batch and `Reject.Allocation`. Failures carry only a
closed `Failure` kind: no path, excerpt, OS or parser message.

## Ordering

`advance` (Quint model `model.qnt`, replayed in `replay/`): cancellation is sampled before
the first item and between items; a started item always finishes and commits once, in
order; under Stop the first error is committed and ends the batch; completion beats a later
cancel; terminal states absorb every event; no suffix item is read.

## Parity matrix

| Area | Rust vector (a5e62e1) | Odin behavior | Status |
| --- | --- | --- | --- |
| CSV basic | `name,value\nalpha,42\n` → table | `\| name \| value \|\n\| --- \| --- \|\n\| alpha \| 42 \|` | same |
| CSV header, no final LF | row only | header plus separator row | improved |
| CSV quote in unquoted field | toggled quote state silently | `Malformed` | improved |
| CSV text after a closing quote | accepted | `Malformed` | improved |
| CSV unterminated quote | `Malformed` | `Malformed` | same |
| CSV `\|` and `\` | pipe escaped, backslash raw | backslash escaped first, then pipe | improved |
| CSV `\r` alone, BOM | `\r` kept inside cells, BOM kept | CR, CRLF → LF; one leading BOM removed | improved |
| CSV controls, DEL, C1, bad UTF-8 | accepted or lossy | `Malformed` | improved |
| CSV wide sparse rows | whole table in memory | two fixed-state passes; rendering stops at the cap | improved |
| Text, Markdown | not a format | strict UTF-8, BOM, newline normalization, no escaping | new |
| RTF fixture `synthetic-unicode.rtf` | `Café and ☃ é end\nSecond line` | identical bytes | same |
| RTF binary, bad escape, overflow, unpaired surrogate, depth over 128, unsupported code page | partly accepted | `Malformed` | improved |
| PDF text | header-only pseudo-PDF with `BT` text accepted | PDFKit through `odin-pdf` only; pseudo-PDF is `Malformed` | improved |
| PDF locked / invalid | text scan | `Encrypted` / `Malformed` | improved |
| Unknown or ZIP/OLE input | extension forced or lossy | `Unsupported`; never plaintext. The local adapter makes the Office and EPUB exceptions below | improved |
| docx, pptx, xlsx, odt, ods, odp, doc, ppt (local exception) | extraction by suffix | Suffix and signature must both fit (`office_candidate`); Detect names the format from 8 bytes, Convert goes through `anydoc/office`. Differences are listed in `docs/migration/noko-office-read.md` section 3 | improved, not yet built or tested |
| EPUB (local exception to the ZIP refusal) | not supported | Pure `detect` still refuses every ZIP. The local adapter selects a `.epub` suffix (ASCII case-insensitive) with a `PK 03 04` head, requires the exact 58-byte first member (stored `mimetype`, flags only `0x0800`, sizes 20, no extra field), then reads the bytes already admitted through `odin-epub` (in memory, one bounded allocator, no member extraction). Ordinary detection reads only a prefix (and still rechecks the descriptor); a candidate with a short or wrong marker stops at the marker. The bundled reader needs the whole file, so a size-capped EPUB with the exact marker is read in full even by Detect, which opens and indexes only; Convert imports every spine occurrence once, joins non-empty pages with two LF bytes and publishes a bounded scalar prefix. Reader failures are `Malformed`, `Limit` or `Allocation`; `Unsupported` comes only from dispatch and the marker | new |
| Roots and path echo | ambient allowed roots, paths in output | one lent directory, leaf names, no paths | changed |

## Open list (not implemented, not pretended)

- Binary XLS and XLSB and other archives: refused as `Unsupported`. Office headers,
  footnotes, comments, speaker notes, sheet names, number formats and repeated
  OpenDocument cells are not read, and `noko connector` and the worker protocol still
  refuse Office files. An EPUB without the canonical first member, or
  renamed away from `.epub`, is also `Unsupported`.
- EPUB: admission prices are conservative units, not measured work; the reader's own
  physical limits (16 MiB per member, 128 MiB summed spine, 384 MiB live heap) bound a
  hostile book's real cost. Images, links, ZIP encryption detection and per-member preflight
  are not exposed.
- Full RTF (tables, fields, other code pages, `\bin` payloads, embedded objects).
- PDF: OCR, raw stream scanning, outlines and forms; native framework time and memory are
  not accounted by Odin; text beyond a truncation point is not decoded.
- External converters, user-supplied binaries, providers, URLs and shell execution.
- A snapshot against a same-user hostile writer, mtime checks, and non-Darwin adapters.
- Root connector catalog, Noko CLI wiring, registry and workflow integration.
- Explicit format forcing and legacy envelopes (dropped on purpose).
- A header row for CSV is assumed (first record); no delimiter sniffing, only comma.
- Semicolon or tab separated values, CSV records with ragged quoting recovery.
