# Reading Word, Excel and PowerPoint files

Slice `noko-office-read`, item N21. Base `a7b0d28`. The Rust reference is
`crates/plugins/anydoc/native` at `3c7ee38`, read with `git show`.

Nothing in this document has been built or run. The only thing executed for the design is the
Python pin calculation of section 7, on the unchanged tree.

## 1. Current gap

| Fact | Where |
| --- | --- |
| A ZIP or OLE signature is always refused | `odin/anydoc/detect.odin`, first lines of `detect` |
| `Format` ends at `Epub` | `odin/anydoc/types.odin:12` |
| `convert_textual` handles CSV, text, Markdown and RTF only | `odin/anydoc/convert.odin`, switch in `convert_textual` |
| The adapter knows one ZIP exception, EPUB, chosen before `detect` | `odin/anydoc/local/run_darwin.odin`, `process` |
| `odin-epub` has a ZIP reader, but every procedure is `@(private)` | `vendor/odin-epub/zip_*.odin` |
| Help text says Office is refused | `odin/connectors/catalog/catalog.odin:105` |
| Two tables are indexed by every `Format` value | `odin/documentcli/json.odin:21`, `odin/connectors/host/dispatch_darwin.odin:55` |
| Pins hash `admit`, `convert`, `detect`, `rtf` and `types` of `odin/anydoc` | `odin/connectors/host/pins.odin:100-110` |

The audit claim (N21, "CSV, text, Markdown, RTF, PDF, EPUB only") is correct.

### What Rust did

- Word `docx`, `docm`: text of `word/document.xml`. PowerPoint `pptx`, `pptm`, `ppsx`, `ppsm`: text
  of `ppt/slides/slide*.xml`. Excel `xlsx`, `xlsm`, `xlsb`, `xls`: shared strings and worksheets,
  cells joined by tab, rows by line feed. `odt`, `ods`, `odp`: text of `content.xml`.
- Word 97 `doc`: the piece table. PowerPoint 97 `ppt`, `pps`, `pot`: text atoms. Binary `xls`:
  `Unsupported`.
- Limits: 10,000 archive entries, 32,000,000 inflated bytes per file, 32,000,000 bytes per OLE
  stream, 32 nested PowerPoint records. The file, Markdown and batch limits already match in Odin.
- Format names: `doc`, `docx`, `ppt`, `pptx`, `excel`, `odt`, `ods`, `odp`.

## 2. User journey

```
noko document detect  --authorize-read --directory "$DIR" --file report.docx
noko document convert --authorize-read --directory "$DIR" --file report.docx --file budget.xlsx --policy continue
```

`detect` answers `"format":"docx"` after reading 8 bytes. `convert` answers one item per file with
the existing fields `index`, `format`, `input_bytes`, `untrusted`, `truncated`, `markdown`. No flag,
field, exit code or stored format changes. A file that cannot be read gives one of the existing
failure words:

| Failure | Meaning here |
| --- | --- |
| `encrypted` | Password protected Office file, or an encrypted archive entry |
| `unsupported` | Binary `.xls`, a compression method other than stored or deflated, ZIP64, or a suffix that does not fit the signature |
| `malformed` | Damaged archive or XML, or the main part is missing |
| `limit` | One of the limits above, or the work budget |

A valid file without text succeeds with empty Markdown, as in Rust.

## 3. Differences from Rust

| Rust | Here | Reason |
| --- | --- | --- |
| All character data of the XML becomes text | Word and PowerPoint: only `t` elements. OpenDocument: only `p` and `h` | Rust also printed drawing offsets, field codes and deleted text |
| Tabs and line breaks are lost | They become tab and line feed | `A<w:tab/>B` became `AB` |
| Text box fallbacks and phonetic guides are printed too | Skipped | They repeat text that is already there |
| Slides sorted by name | Sorted by number, then name | `slide10` came before `slide2` |
| Missing cells are ignored | The cell reference fills the gap with tabs | Values moved under the wrong heading |
| Line breaks inside a cell are kept | One space | One output line is one row |
| `<si/>` is not counted | Counted as an empty string | Later indexes were off by one |
| A shared string is copied for each use | Rendered straight into the bounded output, and charged each time | A small file could ask for terabytes |
| Overlapping `doc` pieces are copied without bound | Charged each time | Same |
| Control characters pass through | Mapped or dropped, see 5.6 | They reach a terminal |
| First `WordDocument` stream anywhere | Only a direct child of the root storage | An embedded document could win |
| Encrypted Office file is `Malformed` | `encrypted` | A useful answer |
| Local and central ZIP names may differ, names may repeat | `Malformed` | Two readers would see two documents |
| Bytes after the end of the archive are ignored | `Malformed` | The end record must be unambiguous |
| Workbook without a worksheet prints its shared strings | `Malformed` | It has no cells |
| DOCTYPE is skipped | `Malformed` | No entity definitions |
| The suffix alone selects a format | Suffix and signature must fit | Existing rule of this package |
| `.xlsb` is accepted, then fails with a missing part | `unsupported` | Same result, said earlier |

Rust's `compressed_container_fixtures` vectors put plain `<doc><p>text</p></doc>` into a Word file.
That is not a Word document, and it yields empty text here.

## 4. Packages and API

```
odin/documentcli --> odin/anydoc/local --> odin/anydoc/office --> odin/anydoc
                                       \-> vendor/odin-pdf, vendor/odin-epub
```

`odin/anydoc` may import only `base:runtime` and `core:unicode/utf8` (checked by
`tests/anydoc/check.py`), so decompression cannot live there. The new package has no file, host or
vendor access.

### `odin/anydoc` (changes)

`types.odin`: append to `Format`, after `Epub`, in this order: `Doc, Docx, Ppt, Pptx, Excel, Odt, Ods, Odp`.
Existing values keep their numbers, because `odin/workerhost/proto.odin` sends them.

New file `office.odin`:

```odin
// The Office format of a complete 8 byte head and a leaf name, or Unknown.
office_candidate :: proc(name: string, head: []u8) -> Format
```

| Head | Suffix, ASCII case-insensitive, after the last dot | Format |
| --- | --- | --- |
| `PK 03 04` | `docx`, `docm` | `Docx` |
| `PK 03 04` | `pptx`, `pptm`, `ppsx`, `ppsm` | `Pptx` |
| `PK 03 04` | `xlsx`, `xlsm`, `xls` | `Excel` |
| `PK 03 04` | `odt` / `ods` / `odp` | `Odt` / `Ods` / `Odp` |
| `D0 CF 11 E0 A1 B1 1A E1` | `doc` | `Doc` |
| same | `ppt`, `pps`, `pot` | `Ppt` |
| same | the Word, PowerPoint and Excel suffixes of the ZIP rows | same format: an encrypted file, or an old workbook |

Everything else is `Unknown`. A head shorter than 8 bytes is `Unknown`. `detect` itself does not
change: it still refuses every ZIP and OLE head, so `noko connector` and the worker protocol, which
call only `detect`, keep refusing Office files. `magic_matches` returns false and `convert_textual`
returns `Unsupported` for the new values.

### `odin/anydoc/office` (new, `package anydoc_office`)

Imports: `base:runtime`, `core:compress`, `core:compress/deflate`, `core:hash`, `core:io`,
`core:unicode/utf8`, `core:slice` and `odin/anydoc`. One public procedure:

```odin
MUTANT :: #config(OFFICE_MUTANT, "") // empty in every shipped build

// `input` and `out` are borrowed for the call. Nothing is retained and every allocation is
// released before the return. On failure `length` is 0.
convert :: proc(format: anydoc.Format, input, out: []u8, b: ^anydoc.Budget, l: anydoc.Limits,
	allocator: runtime.Allocator) -> anydoc.Convert_Result
```

| File | Content |
| --- | --- |
| `office.odin` | Constants, `MUTANT`, `convert`, checked reads |
| `zip.odin` | Directory, selection, one part at a time |
| `xml.odin` | Scanner, attributes, character references |
| `text.odin` | Output writer; Word, PowerPoint and OpenDocument text |
| `sheet.odin` | Shared strings, cell references, rows |
| `ole.odin` | Compound file |
| `legacy.odin` | `doc` and `ppt` text |
| `office_test.odin`, `legacy_test.odin` | Tests |
| `proofs/Office.lean` | Section 8 |

Everything except `convert` and `MUTANT` is `@(private)`.

## 5. Behaviour

### 5.1 Invariants

- **O1 Ranges.** Every offset and length read from a file goes through `cut`, `rd16` or `rd32`. No
  other code indexes `input` with a value from the file.
- **O2 Bounded memory.** At most one inflated part, plus the shared strings part, is live. Selected
  parts together declare at most 32,000,000 bytes, checked before the first byte is inflated.
- **O3 Bounded work.** Each pass is charged before it runs. Repeated use of the same bytes is charged
  each time.
- **O4 Verified parts.** A part is used only if its size and CRC-32 match the directory.
- **O5 Order.** Slides and sheets appear in ascending number, whatever their order in the archive.
- **O6 One row, one line.** A sheet row never contains a line feed, and column N follows N-1 tabs.
- **O7 Clean text.** Output is valid UTF-8. It has no C0 character except tab and line feed, no DEL
  and no C1 character.
- **O8 Honest.** `truncated` is true when text did not fit. Input is validated to its end even after
  the output is full, except for `doc` pieces (5.9).
- **O9 No partial result.** A failure after some text was written publishes nothing. The written
  bytes stay charged, as for the other formats.

### 5.2 Constants and prices

```odin
MAX_ENTRIES    :: 10_000
MAX_INFLATED   :: u64(32_000_000)
MAX_STREAM     :: u64(32_000_000)
MAX_PPT_DEPTH  :: 32
MAX_COLUMN     :: 16_384 // XFD
EOCD_WINDOW    :: 65_557 // 22 + 65,535
OPEN_PASSES    :: u64(2)
PART_PASSES    :: u64(5) // inflate, checksum, UTF-8, two scans
```

`convert` charges `OPEN_PASSES * len(input)` first. A ZIP part charges `compressed + PART_PASSES * inflated`
before it is inflated. Each reference to a shared string charges its raw length, whether it is
rendered or copied from the cache. A gap between two cells charges one unit per tab written, plus one
for the first tab that does not fit. An OLE chain charges its
length in bytes before it is copied. A `doc` piece charges its byte length. The `ppt` record walk
charges the stream length. A refused charge is `Limit`. All sums are `u64`, and each term is at most
256,000,000 * 5, so they cannot wrap.

Largest live memory: 32 MB of parts, 10,000 directory rows, one inflate window, and 8 bytes per
shared string (at most 32,000,000 / 5 strings, 51 MB). The shared string cache of a workbook adds at
most 4,096 records of 20 bytes and 256 KiB of values, both allocated once. For OLE files: three chains and the sector
list, each no larger than the input and at most 32 MB.

### 5.3 Checked reads (`office.odin`)

```odin
fits :: proc(off, n, total: u64) -> bool {return off <= total && n <= total - off}
cut  :: proc(b: []u8, off, n: u64) -> (part: []u8, ok: bool)
rd16 :: proc(b: []u8, off: u64) -> (v: u16, ok: bool)
rd32 :: proc(b: []u8, off: u64) -> (v: u32, ok: bool)
```

Convert file values to `u64` before adding. `ok == false` is always `Malformed`.

### 5.4 ZIP (`zip.odin`)

```odin
Part :: struct {name: string /* borrows input */, number: u64, method: u16, crc, compressed, inflated, local: u32}
Selector :: enum u8 {Document, Slides, Sheets, Content}
zip_parts :: proc(input: []u8, sel: Selector, allocator: runtime.Allocator) -> (store: []Part, count: int, f: anydoc.Failure)
zip_load  :: proc(input: []u8, p: Part, b: ^anydoc.Budget, l: anydoc.Limits, allocator: runtime.Allocator) -> (data: []u8, f: anydoc.Failure)
```

1. Search the last `EOCD_WINDOW` bytes backwards for `PK 05 06` whose comment length reaches the end
   of the file exactly. None: `Malformed`.
2. Disk numbers must be 0, otherwise `Unsupported`. More than 10,000 entries: `Limit`. A directory
   offset of `0xffffffff`: `Unsupported`. Offset plus size must not pass the end record.
3. Allocate `count` rows. Walk the directory inside its own slice. Each record needs `PK 01 02`.
   Flag bits 0, 6 or 13 on any entry: `Encrypted`. A name that is not UTF-8: `Malformed`.
4. Keep the entries of the selector: `Document` is `word/document.xml`; `Slides` starts with
   `ppt/slides/slide`; `Sheets` starts with `xl/worksheets/sheet`, or is `xl/sharedStrings.xml`;
   `Content` is `content.xml`. The prefix forms also end with `.xml`. `number` is the text between
   prefix and `.xml` when it is 1 to 18 digits, otherwise 0. Shared strings are kept with the others.
5. Add up the declared inflated sizes of the kept rows. Above `MAX_INFLATED`: `Limit`.
6. Sort by `number`, then by `name` bytewise (`slice.sort_by`). Two equal names: `Malformed`.
   No kept row: `Malformed`.

On failure `zip_parts` frees its rows and returns nil. On success the caller frees `store` with its
full length and uses `store[:count]`.

`zip_load` checks the local header: signature, the encryption bits, the same method, and the same name bytes. It
uses the sizes and CRC of the directory, because streaming writers leave them 0 in the local header.
Then it charges the part. Method 0 needs equal sizes and returns an owned copy. Method 8 allocates
exactly `inflated` bytes and inflates with the call that `vendor/odin-epub/zip_deflate.odin:44`
uses: `compress.init_context_from_slice`, `deflate.decompress_raw_to_writer` with
`expected_output_size` and `max_output_size` set to the size, and a writer that refuses more bytes
than fit. It requires no error, no input left over, and every byte written. A
`runtime.Allocator_Error` is `Allocation`, any other error is `Malformed`. Other methods:
`Unsupported`. Then the CRC. With `inflated == 0`, return an empty nil slice after the checks. After
every `make`, check the error and the length: this toolchain can return a short array without an
error (noted in the same vendor file).

### 5.5 XML (`xml.odin`)

```odin
Token_Kind :: enum u8 {End, Open, Close, Empty, Text, Cdata}
Token :: struct {kind: Token_Kind, name: string /* local name */, attrs: string, text: []u8}
Xml :: struct {data: []u8, pos: int, depth: int}
xml_make  :: proc(part: []u8) -> (x: Xml, ok: bool) // skips one BOM; false unless the whole part is UTF-8
xml_next  :: proc(x: ^Xml) -> (t: Token, ok: bool)  // false is Malformed
attribute :: proc(attrs, name: string) -> (value: string, found: bool)
Chars :: struct {data: []u8, pos: int, raw: bool}
chars_next :: proc(c: ^Chars) -> (r: rune, ok: bool, end: bool)
```

- Comments, `<? ?>` and CDATA are recognised. `<!` followed by anything else is `Malformed`.
- A tag ends at the first `>` outside quotes. A `<` before that end is `Malformed`. An empty name is
  `Malformed`. The local name is the part after the last colon, so the prefix does not matter.
- `depth` is the number of open elements after the token. `Close` at depth 0, and `End` at a depth
  other than 0, are `Malformed`. Closing names are not compared with opening names.
- `chars_next` decodes `&lt; &gt; &quot; &apos; &amp;`, `&#N;` and `&#xN;`, once. A bad numeric
  reference is `Malformed`. Any other `&` stays as it is. CDATA is not decoded. A character outside
  the XML 1.0 set is `Malformed`, also when it comes from a reference.
- The scanner never moves backwards, does not recurse and does not allocate.

### 5.6 Output (`text.odin`)

```odin
Out :: struct {
	sink:  ^anydoc.Sink, // lifetime: the frame of convert
	gap:   string,       // written before the first visible character of the next section
	mark:  int,          // end of the last visible character
	some:  bool,         // a section already produced text
	any:   bool,         // this section produced text
	line:  bool,         // the last character was a line feed
	flat:  bool,         // sheet cell: whitespace becomes one space each
}
out_begin :: proc(o: ^Out)          // new section: any = false, line = false, mark = sink.len
out_rune  :: proc(o: ^Out, r: rune)
out_break :: proc(o: ^Out)          // line feed, unless the section is empty or already ends in one
out_end   :: proc(o: ^Out)          // drops trailing whitespace: if !sink.omitted, sink.len = mark and sink.full = false
```

`out_end` must reopen the sink. `sink_put` sets `full` also when only whitespace did not fit, and then
refuses every later write. After the rewind that space is free again, so the next slide, atom or cell
must be able to use it. `full = false` is right even when `mark == len(buf)`: the next `sink_put` finds
no room and sets `full`, and `omitted` if it was content. When `omitted` is set, nothing is rewound or
reopened, because text was already lost and later text must not follow it.

For the same reason every early stop in 5.7 and 5.9 tests `sink.omitted`, never `sink.full`: `full`
alone can mean that only trailing whitespace was dropped.

`out_rune`, in this order:

1. Drop DEL and U+0080 to U+009F.
2. `flat`: tab, CR and LF become a space. Otherwise CR becomes LF.
3. Whitespace is space, tab or LF. If it comes before the first visible character, drop it.
4. Before the first visible character, if `some`, write `gap` with `content = false`.
5. Write with `sink_put_rune`; `content` is false for whitespace. After a visible character set
   `any` and `some`, and set `mark = sink.len` unless `sink.omitted`.

Word, PowerPoint and OpenDocument share one walker:

```odin
Flavor :: enum u8 {Word, Slide, Open_Document}
xml_text :: proc(part: []u8, flavor: Flavor, o: ^Out) -> anydoc.Failure
```

| Element (local name) | Word | Slide | OpenDocument |
| --- | --- | --- | --- |
| Text is taken inside | `t` | `t` | `p`, `h` |
| `out_break` at the end of | `p` | `p` | `p`, `h` |
| Line feed, always | `br`, `cr` | `br` | `line-break` |
| Tab | `tab` without attributes | `tab` without attributes | `tab` |
| One space | | | `s` |
| `-` | `noBreakHyphen` | | |
| Whole subtree skipped | `Fallback` | `Fallback` | `annotation`, `tracked-changes` |

A `tab` with attributes is a tab stop of the paragraph format. Two integers hold the state: the depth
where text started and the depth where skipping started, 0 when off. The outermost element wins, and
its `Close` turns the state off. The row for line feeds and tabs applies to `Open` and `Empty`.
Scanning continues after text was omitted.

`convert` runs one section per part and joins sections that have text with two line feeds.

### 5.7 Sheets (`sheet.odin`)

```odin
Span :: struct {start, end: u32} // inside the shared strings part
shared_table :: proc(part: []u8, allocator: runtime.Allocator) -> (table: []Span, f: anydoc.Failure)
column_of    :: proc(ref: string) -> (column: int, ok: bool) // "C7" is 3
Shared       :: struct {part: []u8, table: []Span, cache: Cache} // owned by sheets_convert
sheet_text   :: proc(sheet: []u8, s: ^Shared, o: ^Out, rows: ^u64, b: ^anydoc.Budget, l: anydoc.Limits) -> anydoc.Failure
```

- `shared_table` scans once to count `si` elements and to check every character, allocates exactly
  that many spans, then scans again to fill them. `<si/>` is an empty span. An `si` inside an `si` is
  `Malformed`. A span is the text between the tags, so it is a balanced piece of XML.
- `column_of`: 1 to 3 letters `A` to `Z`, then 1 to 7 digits, nothing else. The result must be at most
  16,384. `A` = 1, `Z` = 26, `AA` = 27, `AZ` = 52, `BA` = 53, `ZZ` = 702, `XFD` = 16,384, `XFE` is refused.
- Rows count only inside `sheetData`, cells `c` only inside `row`. A row without cells gives no line,
  as in Rust. The first cell of any later row, on any sheet, first writes a line feed.
- `previous` is the column of the last cell and starts at 0 in every row. The column is that of attribute
  `r`, or `previous + 1` without `r`. It must be larger than `previous` and at most `MAX_COLUMN`, in both
  cases, otherwise `Malformed`. Write `column - max(previous, 1)` tabs, then set `previous = column`.
  So a first cell `A1`, or one without `r`, gets no tab, a first cell `C1` gets two, and `B1` after `A1`
  gets one. Tabs and row line feeds are written with `content = true`. The tabs of one gap are charged
  first, then the fitting ones are filled in bulk. Stop writing and charging tabs once `sink.omitted`
  is set.
- Cell text: `flat = true`, `gap = ""`, `out_begin` after the tabs, `out_end` at the end of the cell.
- Attribute `t` equal to `s`: the digits of `v` are an index into the table. No digits, another
  character or an index out of range is `Malformed`. Charge the span length, then print the `t`
  elements of the span, without `rPh`. If `sink.omitted` is already set, check the index only.
- A cell with `t="s"` needs a first `v` that names a string: an empty cell element, a missing `v` or
  an empty one is `Malformed`. A cell of another type, or a styled blank, may be empty.
- The flat value of a shared string (leading whitespace dropped, trailing spaces kept) is rendered
  into the cell that first references it and, when the cell took it whole, copied from there into a
  direct-mapped cache for later references. A value without room in the cache, or whose slot holds
  another string, is rendered each time. No reference renders a value twice. Output and charges are
  the same either way.
- Text and CDATA that are not printed (skipped subtrees, instructions, formulas, unused cell content)
  must still be XML characters, also after the output is full.
- Any other type: print `v`. If the cell had no `v`, print the `t` elements inside `is`, without `rPh`. `f`
  is ignored. Whichever of `v` and `is` comes first is used, and later ones are ignored.
- Booleans stay `1` and `0`, dates stay numbers, as in Rust.

`convert` for Excel loads the shared strings first, if present, and keeps them. Then it loads, prints
and frees one sheet after another. A workbook without a sheet is `Malformed`.

### 5.8 Compound files (`ole.odin`)

```odin
Compound :: struct {
	input:      []u8,  // borrowed
	sector:     u64,   // 512 or 4096
	sectors:    u64,   // len(input) / sector
	fat:        []u32, // owned: sector numbers of the FAT
	directory:  []u8,  // owned
	root_start, mini_fat_start, mini_fat_count: u32,
	root_size:  u64,
	allocator:  runtime.Allocator,
}
ole_open    :: proc(c: ^Compound, input: []u8, b: ^anydoc.Budget, l: anydoc.Limits, allocator: runtime.Allocator) -> anydoc.Failure
ole_destroy :: proc(c: ^Compound) // safe after a failed open and when repeated
ole_find    :: proc(c: ^Compound, name: string) -> (entry: int, found: bool, f: anydoc.Failure)
ole_read    :: proc(c: ^Compound, entry: int, b: ^anydoc.Budget, l: anydoc.Limits) -> (data: []u8, f: anydoc.Failure) // caller frees
```

- Header: signature, major version at 26, byte order `0xfffe` at 28, sector shift at 30, mini shift 6
  at 32. Version 3 goes with shift 9 and version 4 with shift 12; any other pair is `Malformed`. FAT
  sector count at 44, directory start at 48, mini FAT start at 60, mini FAT sector count at 64, DIFAT start at 68, DIFAT count at
  72, 109 numbers from 76. Counts above `sectors` are `Malformed`. Collect the numbers that are not
  `0xffffffff` until there are FAT-count of them, then stop; fewer is `Malformed`.
- Sector `id` begins at `(id + 1) * sector`. The next sector of `id` is number `id % (sector / 4)` in
  the FAT sector `fat[id / (sector / 4)]`, read from `input`. The FAT itself is not copied.
- A chain is walked twice. The first walk counts to `0xfffffffe`. A number above `0xfffffffa`, a
  failed read, or more steps than `sectors` is `Malformed`, so a cycle ends. More than `MAX_STREAM`
  bytes is `Limit`. Then charge, allocate and copy. A mini chain works the same way on 64 byte pieces of
  the root stream with the mini FAT, and its step limit is the number of mini FAT entries. The mini
  FAT chain must be exactly the header's count of sectors. The root stream is the root entry's declared
  size (at most `MAX_STREAM`, no longer than its chain), so no mini sector lies outside it.
- Directory entries have 128 bytes: name length in bytes with the final zero at 64, type at 66, left,
  right and child at 68, 72 and 76, start at 116, size at 120. Entry 0 must have type 5. A size is the word at 120; version 4 adds the word at 124 as
  its high half, and version 3 ignores it.
- `ole_find` visits only the children of the root, through left and right, with a fixed stack of 64
  entries. More visits than entries, a number outside the directory, or a full stack is `Malformed`.
  A stream (type 2) needs an even name length from 2 to 64. Names are compared as UTF-16, exactly.
- `ole_read`: size above `MAX_STREAM` is `Limit`. Below 4,096 bytes use the mini stream, loaded for
  this call and freed before it returns. A chain shorter than the size is `Malformed`. Return a slice of
  exactly `size` bytes: allocate that length and copy only those bytes, because `delete` needs the
  allocated length.

`convert` on an OLE head: a root stream `EncryptedPackage` is `Encrypted`. Otherwise, for `Excel`, a
stream `Workbook` or `Book` is `Unsupported`; every other mismatch is `Malformed`.

### 5.9 Old Word and PowerPoint (`legacy.odin`)

**`doc`.** `WordDocument` needs magic `0xa5ec` at 0. Flags at 10: bit `0x0100` is `Encrypted`, bit
`0x0200` selects `1Table` instead of `0Table`. The piece table is at the offset stored at `0x1a2` with
the length at `0x1a6`. Skip blocks of type 1 (`u16` length at +1, total 3 + length). Then type 2, `u32`
length at +1, data at +5. The data length minus 4 must be a multiple of 12. With `n` pieces there are
`n + 1` positions, then `n` records of 8 bytes with the file offset at +2. Positions must not
decrease. Bit `0x40000000` means one byte per character at half the offset, windows-1252; otherwise
UTF-16. Every piece range is checked. A piece is charged and decoded only while `sink.omitted` is false.
A piece that only holds whitespace or hidden text after the last visible character therefore does not
count as truncation.

**`ppt`.** Read `PowerPoint Document`. If a stream `Current User` exists and holds `0xf3d1c4df` at
12, the answer is `Encrypted`. Walk the records without recursion, using a fixed array of 33 end
offsets. A header has 8 bytes: version in the low 4 bits of the first `u16`, type at 2, length at 4.
Version 15 is a container. More than 32 levels is `Limit`. A child that passes its parent's end is
`Malformed`. Type 4000 is UTF-16 (odd length is `Malformed`), type 4008 is one byte per character,
Latin-1. Each atom is one section with `gap = "\n"`.

Characters of both formats, before `out_rune`:

| Code | Result |
| --- | --- |
| `0x0d`, `0x0b`, `0x0c` | line feed |
| `0x07` | tab (table cell) |
| `0x1e` | `-` |
| `0x13`, `0x14`, `0x15` in `doc` | field begin, separator, end: the code is hidden, the result is printed |
| other values below `0x20`, except tab and line feed | dropped |
| single surrogate | U+FFFD, as in Rust. A pair split over two pieces is joined |

Fields nest. Keep `level` and `hidden`: begin adds one to `level` and sets `hidden = level` if it was 0;
separator and end set `hidden = 0` if it equals `level`; end also lowers `level` if it is above 0. If
`hidden` is not 0 after the last piece and `sink.omitted` is false, the result is `Malformed`.

## 6. Ownership and failure paths

| Allocation | Owner | Release |
| --- | --- | --- |
| Directory rows | `convert` | `defer delete` of the full `store` |
| Inflated part | the loop body in `convert` | before the next part, on every path |
| Shared strings part and spans | the Excel branch | `defer delete`, after the last sheet |
| FAT list, directory | `Compound` | `ole_destroy` |
| Stream | the `doc` or `ppt` branch | `defer delete` |

- Build in a local, publish once. A procedure that fails after `make` deletes before it returns. No
  `defer` touches a named result.
- Names, tokens, spans and `Out.sink` are borrowed and never leave `convert`.
- No thread, foreign call or global state.
- `convert` returns `{charged = sink.high, failure = f}` on failure and
  `{length, charged, truncated = sink.omitted}` on success.

In `local/run_darwin.odin`, `process`: for Detect, after the EPUB branch, return the candidate format
with `input_bytes = size` if it is not `Unknown`. For Convert, test the candidate after the EPUB
test and before `detect`. In the conversion switch, the eight formats call `office.convert`. The read,
recheck, output charge and rollback code stays as it is.

## 7. Pins

`types.odin`, `detect.odin` and `convert.odin` change, so the four lines
`noko.document.detect 1|2` and `noko.document.convert 1|2` of `odin/connectors/host/pins.lock` change.
The two `noko.pdf.info` lines and the vendor line do not. The Office code is not reachable from
`noko connector` and is not part of the pins.

Write the lines printed by this command. It only hashes files:

```sh
python3 -B - <<'E'
import subprocess, sys
sys.path[:0] = ['tests/connectorhost', 'scripts']
import cli_oracle
vendor = subprocess.check_output(['git', 'rev-parse', 'HEAD:vendor/odin-pdf'], text=True).strip()
print('\n'.join(cli_oracle.expected_lock(vendor)))
E
```

On the unchanged tree it reproduces the current lock exactly. Run it last, after the final edit of
`odin/anydoc`. **After merging with another slice that touches these files, run it again.**

## 8. Lean and Quint

**Quint: none.** Conversion has no state that outlives one call. The batch model
`odin/anydoc/model.qnt` is unchanged and still covers order, policy and cancellation.

**Lean**, `odin/anydoc/office/proofs/Office.lean`, namespace `Office`, no `sorry`, no axioms:

1. `fits off n total := off ≤ total ∧ n ≤ total - off`.
   `fits_sound : fits off n total → off + n ≤ total`,
   `fits_complete : off + n ≤ total → fits off n total`.
2. `sector_no_wrap : id < 2^32 → ss ≤ 4096 → (id + 1) * ss + ss < 2^64`.
3. `column a b c := (a * 26 + b) * 26 + c`.
   `column_bound : a ≤ 26 → b ≤ 26 → c ≤ 26 → column a b c ≤ 18278`. Examples by `decide`: `A` 1,
   `Z` 26, `AA` 27, `ZZ` 702, `XFD` 16384, `XFE` 16385.
4. `prices_no_wrap : s ≤ 256000000 → c ≤ 256000000 → u ≤ 32000000 → 2 * s + (c + 5 * u) < 2^64`.

`omega` should close 1, 3 and 4 after unfolding. For 2 first derive
`(id + 1) * ss ≤ 2^32 * 4096` with `Nat.mul_le_mul`. The proof covers the arithmetic only, not the Odin
code. The package tests hold the Odin procedures to the same values.

## 9. Acceptance tests

Expected values come from the Rust tests, from the file format, or are written by hand. None is
copied from output.

### 9.1 Package tests (`odin/anydoc/office`)

A test helper builds stored archives from `(name, text)` rows, with its own bitwise CRC-32, not
`core:hash`. Deflate is covered by the Rust fixtures, loaded with `#load`.

| Test | Expectation |
| --- | --- |
| `rust_fixtures` | docx `Blue lantern\nAcross the pond`; pptx `Amber kite\nNorth wind`; odt `Silver otter\nRiver bend`; ods `Green pear\nSeven boxes`; odp `Quiet planet\nThird moon`; shared strings `Maple\tOrchid`; cells `\t3\tOrchid\nTenth` |
| `word_text_rules` | tab, break, hyphen; `delText`, `instrText`, `posOffset`, `Fallback` and tab stops absent; `東京` kept; a `x:t` prefix works |
| `slides_in_number_order` | archive order 10, 2, 11, 1 gives `one\n\ntwo\n\nten\n\neleven` |
| `sheet_cells` | A1 and C1 give `a\t\tc`; a row that starts at C1 gives `\t\tc`; two cells without `r` give `a\tb`, and the next row starts again at column 1; a cell without `r` after `XFD1` is `Malformed`; `<si/>` counts; `rPh` absent; a line break in a cell is a space; an index out of range, a repeated column and `XFE1` are `Malformed` |
| `column_vectors` | the values of 5.7; `A`, `1`, `a1`, `AAAA1`, `A1x` refused |
| `xml_rules` | `&#65; &#x1F680; &amp;#38; &amp;amp;` gives `A 🚀 &#38; &amp;` (Rust); `&#xD800;`, `&#1114112;`, `&#0;`, DOCTYPE, an open tag, an extra close and bad UTF-8 are `Malformed`; `>` in a quoted attribute is fine; CDATA is literal |
| `zip_refuses_damage` | one changed content byte, a local name that differs, a repeated name, a cut directory, trailing bytes: `Malformed`. Flag 1: `Encrypted`. Method 12: `Unsupported`. 10,001 entries: `Limit` |
| `zip_total_limit` | two slides that each declare 16,000,001 bytes: `Limit`, and work is only `2 * size` |
| `work_is_exact` | a stored docx of size S with a part of U bytes uses `2*S + 6*U`; one unit less is `Limit` with length 0 |
| `shared_strings_are_charged` | a 100,000 byte `si` without text, used 2,000 times: work cap 100,000,000 gives `Limit` |
| `truncation` | for every cap from 0 to full length the result is the longest prefix of whole characters, and `truncated` is `cap < full`. Run it on a docx, and on the inputs of `trailing_space_reopens` |
| `trailing_space_reopens` | two slides `ab` + 8 spaces and `c`, cap 5: `ab\n\nc`; cells `a` + 8 spaces and `b`, cap 3: `a\tb`; `ppt` atoms `ab` + 8 spaces and `c`, cap 4: `ab\nc`; `doc` pieces `ab` + 8 spaces and 4 spaces, cap 2: `ab`. `truncated` is false in all four |
| `doc_pieces` | Rust vector `Invented “green” planet €`; a UTF-16 piece after a one-byte piece; a surrogate pair split over two pieces; a field prints only its result |
| `doc_piece_bomb` | 1,000 pieces over the same 3,000 hidden bytes with work cap 1,000,000: `Limit` |
| `ppt_atoms` | Rust vector `Invented blue satellite`; two atoms join with a line feed; 33 nested containers: `Limit`; a child past its parent: `Malformed` |
| `compound_damage` | FAT cycle, directory cycle, `junk` after the signature: `Malformed`; `EncryptedPackage`: `Encrypted`; `Workbook`: `Unsupported`; `WordDocument` only inside a sub-storage: `Malformed` |
| `allocation_failures` | fail allocation 1, 2, ... for docx, xlsx, doc and ppt until none is hit: only `Allocation` or the full result, no leak, no bad free |

`odin/anydoc/office_test.odin` checks every row of the `office_candidate` table, upper case, a short
head, `a.docx` with text content, `a.xlsb`, `a.zip` and `docx` without a dot. The existing
`detect_vectors` must stay unchanged and valid.

### 9.2 Files and CLI

`tests/anydoc/office_fixtures.py` builds files with Python's `zipfile` and `struct`.
`tests/anydoc/office_cases.txt` has the same four columns as `cases.txt`, at most 50 rows, with goldens in
`tests/anydoc/golden/office_*.out`. The anydoc consumer runs it as a second batch, and the document CLI
oracle adds the rows to its cases, so both existing gates cover Office too.

| File | Result |
| --- | --- |
| seven Rust fixtures | `None`, the texts above |
| `rich.docx`, `MACRO.DOCM`, `eleven.pptx`, `SHOW.PPSX`, `sparse.xlsx`, `letter.doc`, `talk.ppt` | `None` and a hand written golden |
| `empty.docx` | `None`, empty golden |
| `locked.docx` (OLE with `EncryptedPackage`), `flag1.docx` | `Encrypted` |
| `old.xls`, `renamed.docx` (text content), `book.xlsb` | `Unsupported` |
| `badcrc.docx`, `doctype.docx`, `nopart.docx` | `Malformed` |
| `bomb.docx` (32,000,001 spaces in the document part) | `Limit` |

Existing expectations that change: `sheet.xlsx`, `report.docx` and `legacy.doc` in `cases.txt` become
`Malformed` (a signature followed by zeros). `detect` of `sheet.xlsx` becomes `excel` in
`tests/anydoc/consumer/main.odin:200-202` and `tests/documentcli/cli_oracle.py:398-402`.

### 9.3 Mutation controls

Each is one `MUTANT == "name"` branch. The run must fail in the named test.

| `OFFICE_MUTANT` | Defect | Test |
| --- | --- | --- |
| `slide_order` | sort by name only | `slides_in_number_order` |
| `skip_crc` | checksum ignored | `zip_refuses_damage` |
| `no_total` | sum of sizes not checked | `zip_total_limit` |
| `next_string` | shared index plus one | `sheet_cells` |
| `free_strings` | shared strings not charged | `shared_strings_are_charged` |
| `keep_deleted` | text taken outside `t` | `word_text_rules` |
| `stay_full` | `out_end` does not reset `sink.full` | `trailing_space_reopens` |

`zip_total_limit` declares sizes the data does not have, so `no_total` ends as `Malformed` and never
allocates more than 32 MB.

## 10. The mise task

Add at the end of `mise.toml`, and add `"verify:office-read"` as the last entry of `[tasks.test] depends`:

```toml
[tasks."verify:office-read"]
description = "Verify Word, Excel, PowerPoint and OpenDocument reading: package boundary, Lean range proof, package tests with fatal bad memory, mutation controls, connector pins, and noko document over private files"
depends = ["noko:raven", "verify:packages", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
python -B tests/anydoc/office_check.py
'''
```

`tests/anydoc/office_check.py` follows `tests/anydoc/check.py`: `RAVEN_RUN_DIR` is required, logs go to a
new directory under `.raven`, and modes come from `scripts/check_modes.py`. Steps:

1. `deps.py odin/anydoc/office --require odin/anydoc --forbid odin/anydoc/local --forbid vendor --forbid odin/cmd --forbid odin/connectors --forbid-tests-under odin/anydoc/office`,
   and `deps.py odin/anydoc/local --require odin/anydoc/office`.
2. Source rules: the imports of non-test files are those of section 4; no `foreign`; no `#no_bounds_check`.
3. Lean: banned words, `raven lean prove`, and a copy with a false example that must fail.
4. `odin test odin/anydoc/office` and `odin test odin/anydoc` for each mode of
   `check_modes.select(("none", "speed"))`, with `-vet`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and
   `ODIN_TEST_THREADS=1`. Require the exact number of finished tests.
5. The seven controls with `-o:none`. The build must succeed: require the test's name in the output and
   no compiler error, so a control that does not compile is not counted.
6. `pins.lock` equals `cli_oracle.expected_lock`.
7. `check_modes.noko()` in a private directory of mode 0700 with a private `HOME`: `detect` and `convert`
   for all rows of `office_cases.txt`, in chunks of 10 with `--policy continue`. Compare format, failure, `truncated`
   and exact Markdown. Then `long.docx` (2,000 times `あ`, not in the case file)
   with `--max-output-kib 1`: `truncated` is true and the text is 341 times `あ` (1,023 bytes).

## 11. Implementation steps

1. Read the safety skill and guide, sections 2 to 6.
2. `odin/anydoc/types.odin`: append the eight formats.
3. `odin/anydoc/detect.odin`: add them to the false case of `magic_matches`. `convert.odin`: add them to the
   `Unsupported` case. Change nothing else in these files.
4. `odin/anydoc/office.odin` with `office_candidate`, and `office_test.odin`. Reuse `has_prefix`. Do not
   extend `lower_ext`; compare against a local table.
5. `odin/anydoc/office/office.odin`: constants and checked reads. Then `zip.odin`, `xml.odin`, `text.odin`.
   Run `odin check odin/anydoc/office -vet -no-entry-point` after each file.
6. `sheet.odin`, `ole.odin`, `legacy.odin`, then `convert`.
7. `odin/anydoc/local/run_darwin.odin`: import `office "../office"` and add the three places of section 6.
8. `FORMAT_NAMES` in `odin/documentcli/json.odin` and `odin/connectors/host/dispatch_darwin.odin`: `doc`, `docx`,
   `ppt`, `pptx`, `excel`, `odt`, `ods`, `odp`. In `host_format`, add the formats to the refused case.
9. `odin/connectors/catalog/catalog.odin`, three strings:
   - detect label: `classify local CSV, text, Markdown, RTF, PDF, EPUB and Office documents without converting`
   - convert label: `convert local CSV, text, Markdown, RTF, PDF text, EPUB and Office documents to untrusted Markdown`
   - convert limit: `1 to 10 distinct LEAF names per call, 8 MB total output; binary XLS, other archives and OCR are refused`

   Repeat the two labels in `tests/documentcli/cli_oracle.py:30-35` and `odin/operator/tests/check.py:396-401`.
10. Copy the Rust fixtures into `tests/anydoc/office/` with
    `git show 3c7ee38:crates/plugins/anydoc/native/tests/fixtures/NAME`: `synthetic-structured.docx`, `.pptx`, `.odt`,
    `.ods`, `.odp`, `synthetic-shared-strings.xlsx`, `synthetic-cells.xlsx`.
11. Write `office_test.odin`, `legacy_test.odin` and `proofs/Office.lean`. Trace each test by hand.
12. Write `office_fixtures.py`, `office_cases.txt` and the goldens (no final line feed). Let `fixtures.build` write the
    Office files too, and add them to the dictionary of `build_fixtures` in `cli_oracle.py`.
13. Consumer: parse `office_cases.txt` and call `scenario_all` a second time, after the first call. Update the
    changed expectations of 9.2. In `tests/anydoc/check.py`, the golden mutation control runs the consumer on a
    `tests-shadow` directory that holds only the files copied there: add
    `shutil.copy(TESTS / "office_cases.txt", shadow / "office_cases.txt")` beside the two existing copies.
    In `tests/documentcli/cli_oracle.py`, read both case files into `CASES` at import, as now. The shadow in
    `tests/documentcli/check.py` needs no change: it is set after the import and copies all goldens.
14. Write `office_check.py` and the mise task.
15. Update `odin/anydoc/contract.md` (package table, parity rows, open list) and the Office sentence in
    `docs/migration/surfaces.md:140`.
16. Update `pins.lock` with the command of section 7.
17. Run the shared type check and safety check. Write `notes/noko-office-read/implementation.md`: every test, proof and
    control is NOT RUN. Name the deflate call, the Lean proofs and the hand counted `work_is_exact` value as
    the first things to look at.

Do not edit `vendor/`, `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `odin/cmd/noko/main.odin` or the
operator package itself.

## 12. Left open

- Binary `.xls` and `.xlsb`: also unsupported in Rust.
- External converters (`--anydoc-bin`) and `--format`: dropped earlier on purpose, see `contract.md`.
- Office files through `noko connector` and the worker protocol: still refused.
- Word headers, footnotes and comments in `docx`; speaker notes; sheet names; number and date formats; tables as
  Markdown tables. Rust did not have them either.
- The slide order of `presentation.xml` and a main document part with another name.
- `ppt` files saved incrementally can repeat old text, and master placeholders are printed, as in Rust.
- Repeated OpenDocument cells (`number-columns-repeated`), and encrypted OpenDocument files, which are `Malformed`.
- XML in UTF-16, and mismatched closing names.

### Gekko gaps

None: this slice has no window or GPU code.

### Duplicated code

`odin/anydoc/office/zip.odin` repeats part of the private ZIP reader of `vendor/odin-epub`. The clean fix is a public,
bounded archive API there. That is a change in another repository and a new pin, so it is not part of this slice.
