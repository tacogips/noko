# Writing PDF files with `noko pdf` (N20)

Design. Base commit `a7b0d28`, Rust reference `3c7ee38` (`crates/plugins/pdf/{write,cli-full,cli,core}`).
Nothing below has been built or run. Status words follow the build-free phase: "NOT RUN" until a later phase runs it.

## 1. Verified gap

| Fact | Evidence |
| --- | --- |
| `noko pdf` dispatches info, pages, text, outline and five inspection verbs. No verb writes a PDF. | `odin/pdfcli/host_darwin.odin` `process_main`; `odin/pdfcli/decide.odin` `command_of`; `odin/pdfcli/inspect.odin` `inspect_verb_of`; `odin/cmd/noko/main.odin:624` |
| The help text says "read-only inspection" and "every write other than the extract commands are refused". | `odin/pdfcli/render.odin` `HELP_TEXT` |
| The existing object reader cannot serve here. It is private and accepts only one classic xref section, `%PDF-1.0`..`1.7`, no revision, no xref stream, no object stream, no comment, direct `/Length`. | `odin/pdfinspect/inspect.odin` `read_structure`, `read_trailer`; `odin/pdfinspect/parse.odin` `parse_indirect` |
| `vendor/odin-pdf` is read-only ("Read-only, one-based PDF operations") and has no write or unlock call. It is pinned. | `vendor/odin-pdf/pdf.odin`, `native_darwin.odin` |
| Reusable: the bounded zlib decoder, the descriptor-relative filesystem table, the snapshot reader, the JSON writer, the stderr guard. | `pdfinspect.inflate_zlib`, `pdfinspect.Fs`/`real_fs`, `pdfcli.Host.snapshot`, `pdfcli.Writer`, `pdfcli.quiet_begin` |
| The Rust tool has eleven write operations: merge, split, extract-pages, delete-pages, reorder, rotate, set-metadata, clear-metadata, optimize, encrypt, decrypt. | Rust `cli/src/dispatch.rs` `operation`, `cli-full/src/write_ops.rs` |

The audit row N20 is correct: "No merge, split, edit or encrypt."

## 2. User journey

```
noko pdf merge a.pdf b.pdf c.pdf --output all.pdf
noko pdf split all.pdf --ranges '1-3;4-' --output-dir parts      # parts/part-1.pdf, parts/part-2.pdf
noko pdf split all.pdf --each-page --output-dir pages
noko pdf extract-pages all.pdf --pages 3,1 --output two.pdf
noko pdf delete-pages all.pdf --pages 2 --output fewer.pdf
noko pdf reorder all.pdf --order 3,2,1 --output back.pdf
noko pdf rotate all.pdf --pages 1 --degrees 90 --output turned.pdf
noko pdf set-metadata a.pdf --title 日本語 --output titled.pdf
noko pdf clear-metadata titled.pdf --output bare.pdf
noko pdf optimize a.pdf --output small.pdf
noko pdf encrypt a.pdf --user-password-file pw --output locked.pdf
noko pdf decrypt locked.pdf --password-file pw --output open.pdf
```

Every command reads the inputs, writes a new file (split: a new directory) and prints one line:

```json
{"schema":"noko.pdf.write/1","operation":"split","result":{"warnings":[]},"outputs":["parts/part-1.pdf","parts/part-2.pdf"]}
```

An input is never modified and an existing path is never replaced. On failure nothing is on standard output,
one fixed line is on standard error, and no output exists.

### Options

| Operation | Required | Optional |
| --- | --- | --- |
| merge | 2 to 64 files, `--output FILE` | |
| split | one file, `--output-dir DIR`, exactly one of `--each-page` and `--ranges LIST;LIST...` | |
| extract-pages, delete-pages | one file, `--pages LIST`, `--output FILE` | |
| reorder | one file, `--order LIST` naming every page once, `--output FILE` | |
| rotate | one file, `--pages LIST`, `--degrees 90\|180\|270\|-90`, `--output FILE` | |
| set-metadata | one file, `--output FILE`, at least one of `--title --author --subject --keywords --creator --producer` or `--clear-metadata` | |
| clear-metadata, optimize | one file, `--output FILE` | |
| encrypt | one file, `--user-password-file FILE`, `--output FILE` | `--owner-password-file FILE`, `--algorithm aes-256\|aes-128` (also `aes256`, `aes128`; default aes-256) |
| decrypt | one file, `--output FILE` | `--password-file FILE` (absent: the empty password is tried) |

Options may stand before or after the files. `--` ends them. A value is the next argument unless that argument
starts with `--`. An option given twice, an option of another operation, and an unknown option are usage errors.
`--help` or `-h` before `--` prints the help. `set-metadata --clear-metadata` is the alias Rust has for `clear-metadata`;
together with a metadata value it is a usage error.

LIST is `N`, `N-M`, `N-` joined by commas, numbers 1 to 100000 without leading zero, in the order written.

### Exit codes (the existing `noko pdf` table)

0 success; 1 internal, memory or stdout failure; 2 usage, or a page outside the document; 3 output exists or the output
directory is unusable, input not a regular file; 4 damaged or unsupported PDF; 5 limit; 6 password missing or wrong; 7 file read or write failure.

## 3. Differences from Rust

| Rust | Here | Reason |
| --- | --- | --- |
| Envelope `status`, `tool`, `operation`, `result`, `outputs` | `schema`, `operation`, `result`, `outputs` | The Odin command already replaced the envelope by a schema line; status is the exit code. |
| `result` is `{}` for most operations | always has `warnings` | One shape. optimize also has Rust's `bytesBefore`, `bytesAfter`, `objectsBefore`, `objectsAfter`, `prunedObjects`. |
| `--force` replaces, `--in-place` rewrites the input | not offered; an existing output is exit 3 | The slice is "into a new file". A rewrite of the only copy of a document cannot be undone. |
| split writes into an existing directory and rolls back on failure; a failed rollback leaves a partial set | split creates DIR, which must not exist, with one exclusive rename | There is one commit point, so a partial set cannot be seen and no rollback is needed. |
| `rc4-128` with `--allow-legacy-rc4` | encrypting with RC4 is refused (exit 4). RC4 input can still be decrypted. | RC4 does not protect a new file. |
| Any password, SASLprep in lopdf | encrypt: 1 to 127 (aes-128: 1 to 32) printable ASCII bytes. decrypt: any bytes. | The tree has no SASLprep tables. Another normal form would lock the user out in other readers. An empty user password protects nothing. AES-128 ignores bytes after 32. |
| `--password-stdin` | `--password-file /dev/fd/N`, also `/dev/fd/0` | One secret path. A password is never an argument. |
| Limits adjustable by `--max-*`, child process with a 30 s timeout | fixed limits, one process | The other Odin verbs do this. The work is linear in bounded input. |
| A repeated page in `--pages` is dropped silently | exit 2 | `noko pdf pages --pages` already refuses it. |
| Direct file attachment on a removed page is refused | accepted | Output is built from kept pages, so the removed page's direct objects cannot be copied. |
| Structure tree (accessibility tags) is pruned, or removed with a warning | subset operations always remove it, with Rust's warning text | See section 12. |
| Page labels are copied and then name wrong pages | removed with a warning when the page sequence changes | |
| Output mode 0644 | 0600 | The existing private filesystem table does this. The user can relax it. |

## 4. Invariants

1. **New output only.** The only name that becomes visible is the requested one, by one exclusive rename.
2. **All or nothing.** The rename happens only after every part was produced, checked by CoreGraphics, written, synced and closed.
3. **No removed page.** In subset mode no page object that was not selected is written, and no object reachable only through one.
4. **Closed graph.** Every reference written names an object in the same output, or `null` is written instead.
5. **One number per object.** Each (source, object) gets one new number, on its first reference, and is emitted once.
6. **Exact offsets.** Each xref entry is the byte offset of its `N 0 obj`.
7. **Encrypted output has no plain payload.** Every string and stream except the encryption dictionary, the ID and a signature `/Contents` passes the cipher with a fresh IV.
8. **Secrets stay inside.** A password never reaches argv, output, diagnostics or the heap. Its buffer is zeroed on every exit.
9. **Bounded.** Every loop over input is charged to a limit of section 6. No recursion follows a reference.

This is not redaction: a resource dictionary shared by a kept and a removed page is copied whole, as in Rust. The help says so.

## 5. Packages

New package `odin/pdfwrite`: bytes in, bytes out, no file, no process, no framework call of its own. It imports `../pdfinspect` only for
`inflate_zlib`, and `core:crypto/{aes,sha2,legacy/md5}`, `core:compress/deflate`, `core:slice`, `core:mem`, `core:crypto`. The split is justified by
the consumer (a test, replay or later workflow step can use it without the CLI) and because its state is the object graph,
which `pdfcli` must not see. `pdfinspect` is not edited: its strict grammar is its contract.

`odin/pdfcli` gets the argument parser, the effect shell and the Darwin host. `pdfcli` still must not import `aicli`, `adapter` or `vendor/miko`.
No file in `odin/cmd`, `odin/operator`, `connectors` or `vendor` changes. The five frozen packages are not touched.

### `odin/pdfwrite` API

```odin
// limits.odin
MAX_INPUTS :: 64;  MAX_INPUT_TOTAL :: 256 << 20   // each input is already <= 64 MiB
MAX_SLOTS :: 500_000                              // highest object number + 1, per command total
MAX_PAGES :: 10_000                               // document pages, and pages of one output
MAX_PARTS :: 1_000;  MAX_LIST_BYTES :: 65_536
MAX_NODES :: 8_000_000;  MAX_DEPTH :: 64;  MAX_TREE_NODES :: 200_000
MAX_SECTIONS :: 1_024;  MAX_XREF_ENTRIES :: 2_000_000
MAX_DECODED :: 256 << 20                          // xref and object streams, per command
MAX_PART_BYTES :: 512 << 20;  MAX_TOTAL_BYTES :: 4 << 30
MAX_PROBES :: 1 << 26; MAX_FORM_VISITS :: 1 << 25; MAX_HOPS :: 1 << 27   // see section 6

Status :: enum u8 {Ok, Usage, Damaged, Unsupported, Limit, Password_Required, Wrong_Password, No_Memory, Internal}
Failure :: struct {status: Status, code: string}  // code: a string literal, never input text

Budget :: struct {nodes, decoded, slots, entries, written, probes, form, key_bytes, hops, part_cap: u64}   // one per command, passed by pointer

// source.odin
Source :: struct { /* all fields private by convention; see section 7 */ }
// Borrows `bytes` until source_close. `password` is used only when the file is encrypted.
// use_password = false makes an encrypted file fail with Password_Required.
source_open  :: proc(s: ^Source, bytes: []u8, use_password: bool, password: []u8, b: ^Budget, a: mem.Allocator) -> Failure
source_close :: proc(s: ^Source)                  // accepts partly open and closed sources
source_pages :: proc(s: ^Source) -> int
source_objects :: proc(s: ^Source) -> int         // in-use xref entries
source_encrypted :: proc(s: ^Source) -> bool

// pages.odin (contextless where possible, no allocation in list_syntax and turn)
list_syntax  :: proc "contextless" (spec: string) -> bool
list_resolve :: proc(spec: string, count: u32, out: ^[dynamic]u32) -> Failure  // appends zero-based pages
turn         :: proc "contextless" (old: i64, delta: i32) -> (v: i64, ok: bool)
padded_len   :: proc "contextless" (n: int) -> int

// emit.odin
Mode :: enum u8 {Full, Subset, Merge}
Pick :: struct {source: u32, page: u32, delta: i32}      // delta 0 leaves the rotation as it is
Info_Edit :: struct {clear: bool, set: [Info_Key]Maybe(string)}   // valid UTF-8
Info_Key :: enum u8 {Title, Author, Subject, Keywords, Creator, Producer}
Algorithm :: enum u8 {Aes_256, Aes_128}
Encrypt_Request :: struct {algorithm: Algorithm, user, owner: []u8, has_owner: bool}  // borrowed
Rng :: struct {ctx: rawptr, fill: proc(ctx: rawptr, dst: []u8)}
Warning :: enum u8 {Structure, Page_Labels, Document_Data, Outline, Merge_Data}
Warnings :: bit_set[Warning; u8]
warning_text :: proc "contextless" (w: Warning) -> string

Plan :: struct {
	mode: Mode, picks: []Pick, reordered: bool,      // reordered drops page labels in Full mode
	info: Info_Edit, encrypt: ^Encrypt_Request,      // nil: plain output
	compress: bool,
}
Output :: struct {buf: [dynamic]u8, pages, objects: int, warnings: Warnings}
output_destroy :: proc(o: ^Output)

// One writer serves many outputs of the same sources (split) without clearing per-object state.
Emitter :: struct { /* private by convention */ }
emitter_init    :: proc(e: ^Emitter, sources: []Source, rng: Rng, b: ^Budget, a: mem.Allocator) -> Failure
emitter_write   :: proc(e: ^Emitter, plan: Plan) -> (Output, Failure)   // caller owns Output on Ok only
emitter_destroy :: proc(e: ^Emitter)

// publish.odin: the decision machine of section 9
```

`Source` values live in one `[]Source` made once by the caller and never copied or moved, because the emitter points into them.

### `odin/pdfcli` additions

```odin
Write_Verb  :: enum u8 {None, Merge, Split, Extract_Pages, Delete_Pages, Reorder, Rotate, Set_Metadata, Clear_Metadata, Optimize, Encrypt, Decrypt}
write_verb_of :: proc "contextless" (word: string) -> Write_Verb
write_decide  :: proc(tail: []string) -> Write_Decision      // pure, every string borrows argv
execute_write :: proc(tail: []string, host: Write_Host, a: mem.Allocator) -> int
real_write_host :: proc() -> Write_Host                       // Darwin

Write_Host :: struct {
	base:     Host,                    // snapshot and write only
	fs:       pdfinspect.Fs,           // stat, create, mkdir, write, close, rename_excl, unlink, rmdir, exists
	open_dir: proc(ctx: rawptr, path: string) -> (fd: i32, err: pdfinspect.Fs_Err),
	sync:     proc(ctx: rawptr, fd: i32) -> pdfinspect.Fs_Err,
	secret:   proc(ctx: rawptr, path: string, dst: []u8) -> (n: int, st: Secret_Status),
	agree:    proc(ctx: rawptr, bytes: []u8, pages: int, encrypted: bool) -> bool,
	random:   proc(ctx: rawptr, dst: []u8),
}
Secret_Status :: enum u8 {Ok, Open_Failed, Not_Regular, Too_Large, Read_Failed}
```

## 6. Limits

Rust defaults: 128 MiB per input, 500,000 objects, 10,000 pages, 64 inputs, 1,000 files, 512 MiB output, 4,096 password file bytes.
Kept: objects, pages, inputs, files, output per file, password file. Changed: 64 MiB per input (the existing `MAX_INPUT_BYTES`
of every other verb) and 256 MiB for all inputs of one merge, because the inputs are held in memory together. New: 4 GiB for all split parts together,
the token, nesting and decoded structure limits. The document page limit is checked against the walked tree and against each `/Count`.

Work that repeated references can multiply is counted per command, over all parts, and charged before it runs:

- dictionary pairs compared to classify a listed annotation (`MAX_PROBES`);
- form field references: the roots, the kids scheduled and the kids examined when pruning (`MAX_FORM_VISITS`; the roots
  also fit `MAX_TREE_NODES`);
- dictionary pairs compared to read a destination or GoTo action (`MAX_DEST_PROBES`, apart from the annotation count):
  each search of `/S` or `/D` is charged the pairs of its dictionary plus one, so links that share one wide action pay each time;
- destination steps (`MAX_HOPS`) and the bytes of destination keys decoded (`MAX_DECODED`). A key held by an indirect
  object is decoded once per input and the place its name leads to is kept with that object; whether a part includes that
  page is decided per part. An input without names decodes nothing.

## 7. Reading a source

Grammar in `token.odin`. A node is `{kind: u8, src: []u8, first, count: u32}`:

* `Raw` (number, name, string, hex string, `true`, `false`, `null`): `src` is the exact token in the input or in a decoded object stream. Copying the token keeps
  every number and string byte for byte. Numbers allow only `+-.0-9`; integers are converted on demand with at most 15 digits.
* `Ref`: `first` is the number, `count` the generation. `Array`, `Dict`: `first`/`count` index the `kids` list (dict: key, value alternating).

Comments are skipped. A name keeps its `#xx` bytes; `name_is` decodes while comparing. Names may hold bytes from 0x80. A literal string balances parentheses and
skips the byte after a backslash. Duplicate dictionary keys: the last wins, as in Rust; the emitter writes only the last. To keep this linear for large
dictionaries, the emitter checks duplicates only for dictionaries of at most 64 pairs and copies larger ones as they are.

`source.odin`:

1. Find `%PDF-` in the first 1,024 bytes. All offsets are relative to it. Read the version digits.
2. Find the last `startxref` in the last 2,048 bytes.
3. Follow sections, newest first. The first entry seen for an object number wins. A section is `xref` (subsections, entries read as tokens `offset generation n|f`, then
   `trailer`) or an xref stream (`/W` of three widths 0 to 8, `/Index`, `/Size`). After a table its `/XRefStm` is read, then `/Prev`. An offset seen before is `Damaged "xref-loop"`.
   The trailer keys Root, Info, ID and Encrypt come from the newest section.
4. Object number `>= MAX_SLOTS` is a limit failure, checked before the table grows.
5. Objects are parsed on demand and cached: state `Unread, Reading, Ready`. Meeting `Reading` again is `Damaged "object-loop"`.
   `N G obj` must match the entry. After a dictionary, `stream` followed by LF or CRLF starts a payload of `/Length` bytes. An indirect length is loaded first and must be an integer.
   After the payload optional CR, LF or CRLF and then `endstream` are required. A wrong length is damaged; there is no search and no repair.
6. An object stream is decoded once and its header read once. Offsets must increase and lie inside the body. A member the xref names with this stream and index gets the span from its offset to the next header offset, used or not, and is parsed within that span only: one complete value and padding. The stream itself may not be inside an object stream.

Structure streams accept no filter or one `FlateDecode` with predictor 1 or 10 to 15 (`/Columns`, `/Colors` 1, `/BitsPerComponent` 8). Other filters: `Unsupported "structure-filter"`.
`inflate_zlib` refuses bytes after the checksum, so on `Bad_Data` try again without one and then two trailing bytes when these are CR or LF. Its cap is 8 MiB per stream, which is far above any
real structure stream. Page content, images and fonts are never decoded.

A reference to a free, missing or wrong-generation object is `null`, as the format defines.

Page tree: an iterative walk with an explicit stack, depth at most 64, each node once, `/Type` optional as in Rust `load.rs` `walk`. `/Kids` may be indirect. A zero page document is `Damaged "page-tree"`.
Each stack entry carries the four inherited node indices (MediaBox, CropBox, Resources, Rotate), so there is no climb per page.
A direct inherited `Resources` dictionary is registered once as a virtual object at the end of the object table and inherited as a reference. Otherwise 1,000 pages would copy it 1,000 times.
The result is `pages: []Page{obj: u32, inherit: [4]u32}` and, per object, `role: enum {Plain, Page, Tree}` with the page index.

### Encrypted input

Standard handler only: V2/R3 (RC4, 40 to 128 bit), V4/R4 (crypt filters `V2`, `AESV2`, `Identity`), V5/R6 (`AESV3`). V1, R2, R5 and other handlers are `Unsupported "encryption"`, as in Rust.
The password is tried as user, then as owner password. Comparisons use `crypto.compare_constant_time`. Strings and streams are decrypted when emitted, with the source object number and generation.
Members of an object stream are not decrypted again; the object stream is. With `/EncryptMetadata false` a `/Type /Metadata` stream is copied. A stream with a `/Crypt` filter is unsupported.
For AES the length must be a multiple of 16 and at least 32, and padding must be 1 to 16; otherwise `Damaged "cipher-data"`. An empty string or stream stays empty.

## 8. Writing an output

One queue drives everything. `ref_number(source, obj)` returns the existing number, or takes the next one and appends to the queue. The queue entry is emitted later, so
references never recurse. Per source there are two `[]u32`: `mark` (output serial) and `number`. A new output increments the serial, so nothing is cleared between split parts.
Before each append check the part size, then reserve, then copy.

Layout, chosen so that the strict `noko pdf validate` accepts simple results:

```
%PDF-1.7\n%\xe2\xe3\xcf\xd3\n
1 0 obj\n<catalog>\nendobj\n   2 0 obj\n<pages node>\nendobj\n   pages in order, then the queue
xref\n0 N\n0000000000 65535 f \n%010d 00000 n \n ...
trailer\n<< /Size N /Root 1 0 R [/Info I 0 R] /ID [<..> <..>] [/Encrypt E 0 R] >>\nstartxref\n%d\n%%EOF\n
```

The version is 2.0 when a source is 2.x (header or catalog `/Version`) or the output uses AES-256, else 1.7. Catalog `/Version` is never copied.
ID: a plain output takes the first source's first ID element when there is one, else the digest; the second is always the digest. The digest is the first 16 bytes of SHA-256 over everything before `xref`, so equal input gives equal output.
An encrypted output uses 16 random bytes, fixed before the first object, because AES-128 key derivation needs them.

**Page.** Copy the page dictionary except Parent, Type and the four inheritable keys; write `/Type /Page`, `/Parent 2 0 R` and the effective inheritable values. With `delta != 0` the effective
Rotate is resolved, must be an integer accepted by `turn`, and the new value is written.

**Reference rule.** Tree node: `null`. Page in the picks: its number. Other page: `null`. Dropped object (below): omitted from an array under the keys `Kids`, `Fields`, `CO`, `Annots`, `AF`, otherwise `null`. Anything else: its number.
The rule applies in all modes; in Full mode nothing is dropped.

An object is written once. An array that both a listed key and another key reach, also through a chain of objects that are only references, has two forms only when one of its entries is dropped; then the part is refused as unsupported (`shared-array`), whatever the order of the keys. Otherwise it stays shared.

**Plan checks.** `emitter_write` refuses a Full plan that does not name every page of its source once (`page-coverage`, `page-duplicate`) and a `delta` other than 0, 90, 180, 270 or -90 (`rotate-delta`). In Full mode it drops page labels when the picks are out of order, whatever `reordered` says.

**Streams.** Payload is copied as stored. `/Length` is replaced by the direct new length. With `compress`, a payload of 64 bytes or more without `/Filter` and `/F` is compressed with `deflate.compress_zlib` and used only if smaller; then `/Filter /FlateDecode` is written and `/DecodeParms` omitted.

**Catalog and Info by mode.**

* Full (reorder, rotate, metadata, optimize, encrypt, decrypt): all catalog keys except Pages, Version and, when `reordered`, PageLabels (warning Page_Labels). Metadata is omitted when `info.clear`.
* Merge: only Type and Pages, as Rust. Warning Merge_Data if any source has Outlines, AcroForm, Names, Dests, StructTreeRoot or PageLabels.
* Subset: section 8.1.
* Info of the first source, as Rust. `clear` omits it. `set` replaces the named keys and keeps the others, also for a direct Info dictionary. Values: ASCII as an escaped literal, other text as UTF-16BE hex with a byte order mark.

### 8.1 Subset (extract-pages, delete-pages, split)

Copied catalog keys: Type, Extensions, Lang, PageLayout, PageMode, ViewerPreferences, OutputIntents, OCProperties, Metadata, URI, AA, and the filtered OpenAction, Names, Dests, AcroForm, Outlines.
StructTreeRoot and MarkInfo are left out with warning Structure, PageLabels with Page_Labels, every other key with Document_Data. Page keys `B` and `StructParents` and the outline key `SE` are left out, because their owners are gone.

*Dropped objects.* Per source, built once: `edges`, the objects referenced from each page's `/Annots`, from its `/AF`, and from `/FS` of its FileAttachment annotations, in one compact array with per-page ranges; and `owned: []bool`.
Per part: mark the edges of the picked pages. An owned object without the current mark is dropped. Cost per part is the size of the picked pages, not of the document.
A widget or field (`/Subtype /Widget` or `/FT`) that no page lists but whose `/P` is a page that is not picked is dropped too. Decide this when the object is first referenced; it is loaded then anyway, and loading follows no reference except an indirect stream length.

*Form.* Walk `AcroForm.Fields` once per part (explicit stack, each object once, depth at most 64). A field with a nonempty `/Kids` whose kids are all dropped is dropped. Then AcroForm is copied by the reference rule without `XFA`, and catalog `NeedsRendering` is left out.
A field shared by a kept and a removed page stays with its value, as in Rust.

*Destinations.* `target(source, node)` follows at most 32 references: an array gives the page of its first element; a dictionary continues at `/D`; a name or string is looked up. The answer is `Kept`, `Removed` or `Unknown`. A cycle is Removed, as in Rust. An integer first element or an unknown name is Unknown.
Named destinations are read once per source into a sorted array of token kind, decoded key and node; lookup is a binary search.
A name is looked up in the old `/Dests` dictionary only and a string in the name tree only: `/k` and `(k)` may name different pages.
In every dictionary: `Dest` with a Removed target is left out; `A` with `/S /GoTo` and a Removed target is left out; the same for catalog OpenAction.

*Name trees.* Written as one flat node `<< /Names [...] >>`, which is valid for any size and needs no `/Limits`. `Dests` keeps pairs that are not Removed. `EmbeddedFiles` keeps pairs whose value is not dropped. `JavaScript` and `AP` are copied. Other trees are left out with Document_Data (`Templates` and `Pages` hold hidden pages).
Old `/Dests` is copied with the same filter.

*Outline.* Collect items in preorder with an explicit stack; each object once, at most `MAX_TREE_NODES`, depth at most 64. An item is left out when its target is Removed, or when it has no target, had children and none is left. Children of a left-out item move to its parent's level in place, as in Rust.
Emit each kept item with new Parent, Prev, Next, First, Last and Count and its other keys. Counts, in reverse preorder: `visible(i) = sum over children c of 1 + (c open ? visible(c) : 0)`; Count is `visible`, negated when the source Count was negative, and absent without children.
A cycle, a missing item or a link that is not a reference ends that branch with warning Outline. An empty outline is left out.

### 8.2 Encryption of the output

AES-256: V 5, R 6, Length 256, CF StdCF AESV3, AuthEvent DocOpen, StmF and StrF StdCF, P -4 (all permissions, as Rust), EncryptMetadata true.
From `rng`: 32-byte file key, user validation and key salt (8 + 8), owner salts (8 + 8), 4 bytes for Perms.
`U = H(user, uvs) uvs uks`, `UE = AES256-CBC(H(user, uks), iv 0, no padding, file key)`; `O = H(owner, ovs, U) ovs oks`, `OE` with `H(owner, oks, U)`. U and O are 48 bytes.
`Perms = AES256-ECB(file key, P little-endian ++ FF FF FF FF ++ 'T' ++ 'adb' ++ 4 random)`.

`H(password, salt, udata)`, algorithm 2.B: `K = SHA256(password ++ salt ++ udata)`; `i = 0`; repeat: `K1` is `password ++ K ++ udata` 64 times; `E = AES128-CBC(key K[0:16], iv K[16:32], no padding, K1)`;
the sum of the first 16 bytes of E modulo 3 selects SHA-256, 384 or 512; `K` is that digest of E (whole, 32, 48 or 64 bytes); `i += 1`; stop when `i >= 64` and `int(E[last]) <= i - 32`. Result `K[:32]`.
K1 is at most 64 * (127 + 64 + 48) bytes: a fixed stack array of 15,296 bytes, zeroed afterwards.

AES-128: V 4, R 4, Length 128, AESV2. O and U by algorithms 3 and 5, key by algorithm 2 with 50 extra MD5 rounds. Object key: `MD5(key ++ number[3] ++ generation[2] ++ "sAlT")` with the **new** number and generation 0.

Without an owner password use 32 random bytes as hex (aes-128: the first 32 characters), as Rust. Each string and stream is `IV ++ CBC(PKCS#7)`; stored length `16 + padded_len(n)`. Strings are written as hex. IVs come from a 4 KiB random block that is refilled.
The encryption dictionary is its own object and is not encrypted. `/Contents` of a dictionary that has `/ByteRange` is not encrypted or decrypted. Keys, salts and the block are zeroed with `crypto.zero_explicit` when the output ends, on every path.

## 9. Publishing

`execute_write` in order; the first failure ends it:

1. `write_decide`. Usage stops touch nothing.
2. Read passwords into fixed `[4097]u8` stack buffers (`n > 4096` is a limit failure), strip trailing CR and LF, check the encrypt rules of section 3. A `defer` zeroes them.
3. Snapshot every input through `host.base.snapshot`. Check the running total before each open.
4. `source_open` each; build picks. Only `decrypt` passes a password. `decrypt` of a plain file is accepted and copies it, as Rust.
5. Split the output path into parent and leaf, `open_dir(parent)`; no slash means `.`. The parent may contain symbolic links, as for any shell command; from here on all work is relative to its descriptor.
   `fs.exists(leaf)` true: exit 3 before any work is staged.
6. Create the stage `.noko-pdf-<16 hex from host.random>` in the parent: a file, or for split a directory. On `Exists` try again, at most 8 times. A collision reported after something may have been made ends the command with the residue warning instead. The identity of the stage, and of each split part, is read from its descriptor (`fs.stat`) before it is closed.
7. For each part: `emitter_write`, `agree`, write all bytes, `sync`, `close`, `output_destroy`. Only one part is in memory.
8. Split: `sync` the stage directory. Then, before Seal, look at the names again without following links: the stage must still be the created entry; a file must be regular, mode 0600, owned by this user, under one name and of the written length; a split stage must be a private directory holding exactly its parts (`fs.entries`), each such a file. A difference or a failed lookup is exit 7 and nothing is renamed.
9. `rename_excl(stage, leaf)`. `Exists` is exit 3.
10. `sync` the parent, then close it. A split stage descriptor is closed first. A failed parent sync, or a failed close of either directory descriptor after the rename, is exit 7 with "the output was published but could not be confirmed on disk"; the output stays, nothing is written to stdout and nothing is removed.
11. Write the line. A failure is exit 1 with "the output was published but the result could not be written".

A failure from 6 to 9 removes the parts, then the stage, but only a name that still is the entry this call created. A replaced or unidentifiable entry is left alone. If anything may remain the message ends with ", a private staging file may remain".

The check of step 8 and the rename of step 9 are separate calls. Another writer in the output directory can replace a name between them, and between a check and a removal; the directory is assumed to be the caller's own.

`agree` runs CoreGraphics on the finished bytes, stderr silenced by the existing `quiet_begin`: plain output must open with the expected page count; encrypted output must report `Encrypted`. A disagreement is exit 1, `Internal`, and nothing is published.

The order is decided by a pure machine in `pdfwrite/publish.odin`:

```odin
Pub_Phase :: enum u8 {Start, Staging, Sealed, Committed, Reported, Failed}
Pub_Op    :: enum u8 {Init, Begin, Part, Seal, Commit, Confirm, Report, Clean}
Pub_Err   :: enum u8 {None, Empty, Too_Many, Part_Failed, Short_Batch, Seal_Failed, Collision, Unconfirmed, Report_Failed, Residue, Order}
Pub_State :: struct {phase: Pub_Phase, err: Pub_Err, want, staged: u32, stage_exists, may_commit, committed: bool}
Pub_Input :: struct {op: Pub_Op, parts: u32, ok: bool}
pub_init :: proc "contextless" () -> Pub_State
pub_step :: proc "contextless" (s: Pub_State, i: Pub_Input) -> Pub_State
```

| Phase, op | ok | not ok |
| --- | --- | --- |
| Start, Begin(parts) | parts 0: Failed Empty; over 1,000: Failed Too_Many; else Staging, `want = parts`, `stage_exists` | Failed Part_Failed, no stage |
| Staging, Part | `staged += 1`; if `staged == want` already: Failed Order | Failed Part_Failed |
| Staging, Seal | `staged == want`: Sealed, `may_commit`; else Failed Short_Batch | Failed Seal_Failed |
| Sealed, Commit | Committed, `committed`, `stage_exists = false`, `may_commit = false` | Failed Collision |
| Committed, Confirm | unchanged | `err = Unconfirmed` |
| Committed, Report | Reported | Reported, `err = Report_Failed` if no error yet |
| Failed, Clean | `stage_exists = false` | `err` unchanged, `stage_exists` stays true (residue) |

Clean when `stage_exists` is false changes nothing. Any other pair before the end is Failed Order with `may_commit = false`, except in Committed, where it only records Order: a commit is never undone. After Reported only a missing error is set to Order.
The shell renames only when `may_commit`, and cleans only when `phase == .Failed && stage_exists`.

## 10. Ownership and failure

| Object | Owner | Released |
| --- | --- | --- |
| argv strings | caller | borrowed for the call |
| `[]Snapshot` and its buffers | `execute_write` | `release_snapshot` for each Ok entry, after sources close |
| `[]Source` | `execute_write` | `source_close` each, in reverse, before the snapshots. `// lifetime:` comment on `bytes` |
| nodes, kids, objects, pages, decoded streams, named destinations, edges | their Source | `source_close` |
| Emitter arrays | `execute_write` | `emitter_destroy`, before the sources |
| `Output.buf` | the loop body | `output_destroy` after the part is written. `emitter_write` builds in a local and returns it once; on failure it frees it and returns `{}` |
| parent and stage descriptors | `execute_write` | closed once on every path. The stage file descriptor is closed before the rename and its result is checked. Both directory results are checked after a commit (step 10); on a refusal the earlier error is kept |
| passwords, keys | stack, Emitter | zeroed on every exit |

Every `make`, `reserve` and `append` result is checked before counters move. No node pointer is kept over an append: use indices. There are no threads and no callbacks from foreign code.
Named results are not touched in a `defer`.

Host details (`write_host_darwin.odin`): `open_dir` is `open$NOCANCEL` with `O_RDONLY|O_DIRECTORY|O_CLOEXEC`, EINTR retried; ENOENT gives Missing. `sync` is `fsync` with EINTR retried.
`secret`: `/dev/fd/N` (digits only) is opened without O_NONBLOCK and may be a terminal, pipe or socket; any other path uses the snapshot flags and must be regular. Readiness is polled before every read and the deadline is checked again after the poll, so a silent writer fails after 30 seconds without a byte (`Read_Failed`, exit 7). A handed descriptor that is not a regular file is made non-blocking for the transfer, because another reader could drain it after it became ready; nothing is read if that cannot be set. Its original flags are restored before the result is used, interrupted `fcntl` calls being retried 16 times, and a failed restore or close wipes the bytes and is `Read_Failed`. A process killed during the read leaves the descriptor non-blocking. Read until end or `len(dst)`; short reads and EINTR continue. `random` is `crypto.rand_bytes`.
A killed process can leave one `.noko-pdf-*` name behind, never a partial output under the requested name.
`agree` and `secret` reuse the private libc declarations of `host_darwin.odin`; add only `fsync`.

## 11. Proofs, model, tests

**Lean** `odin/pdfwrite/proofs/Write.lean`, namespace `PdfWrite`, over `Int` and `Nat`:

* `turn_mod`: for `old % 90 = 0` and `delta` in {90, 180, 270, -90}, `(old % 360 + delta + 360) % 360 = (old + delta) % 360`.
* `turn_range`: the result is at least 0, below 360 and divisible by 90.
* `padded_multiple`, `padded_bounds`: `n - n % 16 + 16` is divisible by 16, above `n` and at most `n + 16`.
* `offset_digits`: `536870912 < 10^10`, so every offset has ten digits.

No `sorry`, `admit`, `native_decide` or new axiom. The vectors are also run against production in `pages_test.odin`: turn (0,90)=90, (270,90)=0, (0,-90)=270, (-90,-90)=180, (450,180)=270, (45,90) refused, (`min(i64) + 8`, 90)=90 (that value is a multiple of 360, so nothing may overflow); padded 0=16, 1=16, 15=16, 16=32, 17=32.

**Quint** `odin/pdfwrite/publish.qnt`, written from the table of section 9, same shape as `odin/pdfinspect/publish.qnt`. Invariant `safe`: `committed` implies `staged == want`, `want >= 1` and not `stage_exists`; `may_commit` implies Sealed, no error and a full batch; Failed implies not `committed`; Reported implies `committed`.
Named runs: `one_file_run`, `three_parts_run`, `part_failure_run` (ends with Clean ok), `short_batch_run`, `collision_run`, `residue_run`, `late_report_run`, `unconfirmed_run`, `too_many_run`. Replay `odin/pdfwrite/replay/main.odin` feeds the inputs to `pub_step` and compares every field.

**Mutation controls**, compile-time seed `PDF_WRITE_MUTANT` (0 in every shipped build), driver `odin/pdfwrite/tests/mutants.py`:

| Seed | Defect | Must fail | Must still pass |
| --- | --- | --- | --- |
| 1 | Seal accepts a short batch | replay of `short_batch_run` at Seal | all other runs |
| 2 | a refused rename is a commit | replay of `collision_run` at Commit | all other runs |
| 3 | a reference to a page that was not picked is numbered instead of `null` | `test_removed_page_is_not_reachable` | `test_merge_order` |
| 4 | xref offset is one too high | `test_xref_offsets_name_their_objects` | `test_list_grammar` |
| 5 | the object key uses the source number | `test_aes128_string_opens_with_new_number` | `test_merge_order` |

A control counts only when the build succeeds, the named test fails and the named passing test passes.

**Odin tests** (all files `#+test`). Fixtures are built in the test by a small builder that computes its own offsets; expected text is written by hand. A test-only scanner reads the output's xref and slices `N 0 obj ... endobj`; it does not call the package reader.

*pdfwrite*: 
1. `test_list_grammar`: `3,1`, `1-`, `2-2` resolve with count 3 to [2,0], [0,1,2], [1]; ``, `0`, `01`, `1,,2`, `3-1`, `4`, `1-2,2`, `-1`, `1-2-3` are usage failures.
2. `test_merge_order`: contents `one`, `two`, `three` appear in pages 1, 2, 3; Count 3; the same input twice gives two objects.
3. `test_xref_offsets_name_their_objects`.
4. `test_reference_closure`: every `N 0 R` in the output is below Size and in use; a dangling input reference became `null`.
5. `test_inherited_attributes`: MediaBox and Rotate from the grandparent, CropBox overridden on the page, direct Resources written once for 3 pages.
6. `test_removed_page_is_not_reachable`: marker strings in the removed page's content, link target, widget value, attachment and outline title are absent from the bytes.
7. `test_links_and_names`: a link to a kept page and a URI stay; a named destination of the removed page is absent; a kept one resolves.
8. `test_form_fields`: field with two removed widgets gone, shared field kept with one kid, XFA absent.
9. `test_outline_promotes_children_and_counts`: hand-computed First, Last, Prev, Next and Count for a five-item tree with a closed branch; a cycle gives the warning.
10. `test_full_mode_keeps_catalog`: reorder keeps Outlines, AcroForm and StructTreeRoot, drops PageLabels with the warning; rotate keeps PageLabels.
11. `test_rotation_vectors`, `test_padding_vectors`.
12. `test_xref_stream_and_object_stream`: predictor 12, `/Prev`, hybrid `/XRefStm`; the newest revision wins.
13. `test_damaged_table`: wrong offset, wrong length, loop in Prev, loop in Length, tree cycle, depth 65, missing Root; each with its exact status and code.
14. `test_limits`: slots, pages and output size at the limit and one over, through small overrides of the budget where the constant is too large to build.
15. `test_metadata`: literal escaping of `(\)`, `日本語` as `<FEFF65E5672C8A9E>`, untouched keys stay, clear removes Info and Metadata.
16. `test_optimize`: a stream of 1,000 `a` gets FlateDecode and inflates back; a 10 byte stream is unchanged.
17. `test_crypto_vectors`: FIPS-197 AES-128 and AES-256 blocks, RC4 key `Key` with `Plaintext` = `BBF316E8D940AF0AD3`, CBC of two blocks from SP 800-38A.
18. `test_encrypt_round_trip` for both algorithms: wrong password, user and owner password, no plain marker in the bytes; signature Contents unchanged. `test_aes128_string_opens_with_new_number` derives the key in the test.
19. `test_each_allocation_failure`: an allocator that fails at the n-th request, n from 1 until success, over open, subset write and encrypt; always `No_Memory` and no leak.

*pdfcli* `write_test.odin`, fake `Write_Host` with an operation log: the option table; no host call on usage errors; existing output stops before staging; failures injected at each of open_dir, create, write (short, zero, error), sync, close, agree, rename, parent sync and stdout, with the expected exit code, exact stderr, and the set of names left; stage name retry; password file of 4,096 and 4,097 bytes; password never in stdout or stderr; one part in memory (create and close alternate in the log).

**Real command** `odin/pdfwrite/tests/check.py ABSOLUTE_NOKO`, fixtures from `odin/pdfinspect/tests/pdfgen.py` and `odin/pdfwrite/tests/oracle.py`:

* The outputs are read back with `noko pdf info`, `pages`, `text`, `outline`: these use CoreGraphics and PDFKit, not the new reader. Simple plain outputs must also pass the strict `noko pdf validate`.
* Encrypted outputs are opened with CoreGraphics through `ctypes` (`CGPDFDocumentUnlockWithPassword`, `CGPDFStreamCopyData` on page 1 Contents): refused with a wrong password, opened with the user and with the owner password, content bytes equal to the fixture. No window, no network.
* `oracle.py` holds its own AES (checked against FIPS-197 at start), RC4 and standard handler, and makes R3, R4 and R6 files that `noko pdf decrypt` must open.
* Input files are byte-identical afterwards. The output directory holds exactly the expected names, and no staging name after any refused case.
* A refused case for each exit code 2 to 7.

## Implementation notes (build-free phase)

Differences between this design and the source. Everything is still NOT RUN.

- `Failure` is `union {Fault}` with `Fault :: struct {status, code}`, so that `or_return` works. nil is success.
- `odin/pdfwrite/builder.odin` holds the bounded output buffer and is not in the section 13 file list.
- `Pub_Err` has no `Residue` value. A stage that cannot be removed stays `stageExists` and keeps the first error; the diagnostic says so.
- A page subset (split, extract, delete) of an encrypted source that was opened for decryption is refused as unsupported `encrypted-subset`. No write verb reaches it, because only `decrypt` accepts a password and it keeps every page.
- The Rust optimize step also deletes zero-length streams. This writer keeps them.

## 12. Deliberately open

* `--force`, `--in-place`, `--repair`, `--pretty`, `--max-*`: section 3.
* Pruning the structure tree in subset operations. Rust needs 837 lines for it and falls back to removal. Until then tags are lost with a warning. Full-mode operations keep them.
* Passwords outside ASCII for encrypt: needs SASLprep tables.
* The `workflow-write` step adapter and the connector catalogue entry: they belong to the engine and plugin slices. `pdfwrite` is usable from there.
* Damaged files with a wrong xref or stream length are refused; there is no reconstruction.

Gekko gaps: none. No GPU, window or event code. Nothing duplicated between Emaki and Bukko was seen here.

## 13. Files

New: `odin/pdfwrite/{limits,token,source,xref,crypt_read,crypt,pages,emit,subset,outline,publish}.odin`, `odin/pdfwrite/{fixture_test,pages_test,source_test,emit_test,subset_test,crypt_test,publish_test}.odin`,
`odin/pdfwrite/publish.qnt`, `odin/pdfwrite/proofs/Write.lean`, `odin/pdfwrite/replay/main.odin`, `odin/pdfwrite/tests/{oracle,check,mutants}.py`,
`odin/pdfcli/{write_args,write,write_host_darwin}.odin`, `odin/pdfcli/write_test.odin`.
Changed: `odin/pdfcli/host_darwin.odin` (three lines in `process_main`), `odin/pdfcli/render.odin` (help), `mise.toml` (one task, one name in `[tasks.test]` depends).
Each Odin file stays under 1,000 lines.

## 14. The task

Append `"verify:pdf-write"` at the end of the `[tasks.test]` depends list, and add after `verify:pdf-inspection`:

```toml
[tasks."verify:pdf-write"]
description = "Verify noko pdf merge, split, page, metadata and encryption commands: package boundaries, Lean arithmetic proof, Quint publication model replayed against production, memory-checked Odin tests, mutation controls and the real command against CoreGraphics"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/pdfwrite --require odin/pdfinspect --forbid odin/pdfcli --forbid odin/cmd --forbid odin/adapter --forbid odin/aicli --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/pdfcli --require odin/cliargs --require odin/pdfwrite --forbid odin/aicli --forbid odin/adapter --forbid vendor/miko
work="$RAVEN_RUN_DIR"
mkdir -p "$work/tmp"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
proof=odin/pdfwrite/proofs/Write.lean
if grep -nwE 'sorry|admit|native_decide|unsafe|partial|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
RAVEN_LEAN_SRC="${RAVEN_LEAN_SRC:-$PWD}" .raven/raven lean prove "$proof"
.raven/raven quint check odin/pdfwrite/publish.qnt
odin build odin/pdfwrite/replay $check_plain -vet -vet-packages:main,pdfwrite -out:"$work/replay"
quint test odin/pdfwrite/publish.qnt --match '_run$' --backend rust --seed=12345 --out-itf "$work/{test}.itf.json"
set -- "$work"/*_run.itf.json
test "$#" -eq 9
"$work/replay" "$@"
quint run odin/pdfwrite/publish.qnt --invariant=safe --max-samples=1000 --max-steps=10 --seed=12345 --backend rust --verbosity=1
for mode in $check_flags; do
  odin test odin/pdfwrite -vet "$mode" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/pdfwrite-tests"
  odin test odin/pdfcli -vet "$mode" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/pdfcli-tests"
  tag=$(printf '%s' "$mode" | tr -d '\-:')
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,pdfcli,pdfwrite,pdfinspect,aicli "$mode" -out:"$work/noko-$tag"
  python -B odin/pdfwrite/tests/check.py "$work/noko-$tag"
done
python -B odin/pdfwrite/tests/mutants.py "$work"
'''
```

## 15. Implementation steps

After each step run `odin check odin/pdfwrite -vet -no-entry-point` and the same for `odin/pdfcli`, and the whole type check at the end. Do not build or run.
In this checkout the whole type check fails before any change on `odin/cmd/noko`: the prepared package `.raven/tls` (task `build:http-tls`) is missing. Report that line as such; it is not a defect of this slice, and the package checks do not need it.

1. `limits.odin`: constants, Status, Failure, Budget, one `charge(used: ^u64, n, cap: u64) -> bool` that compares by subtraction, and `PDF_WRITE_MUTANT :: #config(PDF_WRITE_MUTANT, 0)`.
2. `pages.odin`: `list_syntax` reads the grammar with the cap 100,000; `list_resolve` runs it again with the real count and refuses duplicates with one bit per page. `turn` uses `%%`: `r := old %% 360`, refuse `r %% 90 != 0`, return `(r + i64(delta) + 360) % 360`; no step can overflow. Write `Write.lean` next to it.
3. `token.odin`: Node, append helpers that charge `nodes`, `parse_value(s, buf, pos, depth)`, `dict_find` (last match), `name_is`, `node_int`, `decode_string(node, out)`.
4. `xref.odin` and `source.odin`: section 7 in its order. Object record: `{kind: Free|Offset|Member|Virtual, state, gen, at, stm, buf, root, pay_off, pay_len}`. `load(s, num)` returns a Failure; everything else goes through it.
5. `crypt.odin`: CBC over `aes.Context_ECB`, RC4, `H`, key derivation, `encrypt_dictionary`. `crypt_read.odin`: authentication and payload decryption. Call `aes.reset_ecb` when done.
6. `emit.odin`: queue, reference rule, `emit_value` with depth limit, page, stream, catalog for Full and Merge, Info, tail. Charge `written` after each finished part.
7. `subset.odin`, `outline.odin`: section 8.1. The per-source tables are built on the first subset write and kept by the Source.
8. `publish.odin`, `publish.qnt`, `replay/main.odin`: copy the structure of the `pdfinspect` replay and change names, fields and enums.
9. `write_args.odin`: one table of options per verb. Check output names: nonempty, at most 1,023 bytes, no NUL, valid UTF-8, last component not empty, `.` or `..`. Inputs follow the existing rules (`-`, URL, length). Validate every LIST with `list_syntax` before any file is opened. `rc4-128` stops with exit 4.
10. `write.odin`: section 9. Prefix every new private name with `write_`; `usage`, `finish`, `render` and `Stop` are taken. Use the existing `Writer` with limit `4096 + parts * (6 * 1064 + 3)` and `w_escaped` for paths.
11. `write_host_darwin.odin`, then in `process_main` before the inspection branch:
    `if len(tail) > 0 && write_verb_of(tail[0]) != .None {return execute_write(tail, real_write_host(), context.allocator)}`.
    `decide` is unchanged, so its tests that call `merge` an unknown command stay true for that procedure. The real-command cases in `odin/pdfcli/tests/check.py:432-442` (`merge a b`, `decrypt FILE`, `rotate FILE`) stay exit 2, because `--output` is missing. Usage diagnostics keep the two-line form of `usage_line`.
12. `render.odin`: change the headline to "noko pdf: inspect local PDF files and write new ones (macOS)", add the usage lines of section 2, the option list, the limits, "never replaces a file", "not a redaction tool", the password file rule, and correct the sentence about refused writes. Keep every line that `inspect_test.odin`, `outline_test.odin` and `odin/pdfcli/tests/check.py` search for.
13. Tests of section 11, then `oracle.py`, `check.py`, `mutants.py`.
14. `mise.toml`: section 14, nothing else.
15. `notes/implementation.md`: list every test, model, proof and control as NOT RUN. Name first for the build phase: the 2.B hash, xref streams with predictor, `renameatx_np` on the test volume, the `ctypes` signatures, and memory of the 1,000 part split.

## Output progress bound

`noko pdf` and the routes of `noko workflow` that `odin/flowgraph` answers (among them `workflow --help` and
`inspect`) write stdout and stderr through one writer (`odin/pdfcli/stall_darwin.odin`). Other `workflow` routes
have their own writers and are not covered. A stream that takes no byte for 30 seconds is a write failure;
EINTR, EAGAIN and spurious readiness do not extend the time, and no byte is attempted after it.
A blocking stream is made nonblocking for the one transfer (`F_GETFL`, `F_SETFL`) and its exact flags are restored
on every exit; a failed change or restore is a write failure. These are flags of the open file description, so
duplicates such as `2>&1` and the shell that handed the stream over see them while the transfer runs, and a process
killed during it leaves the stream nonblocking. A mutex keeps the transfers of one process from restoring under each
other. A published output file is kept when reporting it fails.
`odin/flowgraph` gets the writer from the composing command and does not import `pdfcli`.
