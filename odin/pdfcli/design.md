# pdfcli design

Status: reviewed design (corrections R1–R10 of `design-review.md` are applied
in place). `proofs/Pdfcli.lean` holds the proved obligations of section 16. No
implementation or tests exist yet. The design review owns `design-review.md`
and `proofs/Pdfcli.lean`.
Toolchain: Odin dev-2026-12, Quint 0.35.0, Lean 4.36.0 through `.raven/raven`.
Nothing was executed while writing this design: the design shell refused the
Odin toolchain and Python. Every native fact that was read from reference code
but not run is listed in section 17 as an assumption with its fallback.

## 1. Purpose and scope

Three read-only commands on one explicitly named ordinary local PDF, macOS
only:

- `noko pdf info FILE`: page count and PDF version.
- `noko pdf pages [--pages SPEC] FILE`: page number, displayed width and
  height, rotation of each selected page.
- `noko pdf text [--pages SPEC] [--max-text-bytes N] FILE`: bounded text of
  each selected page, including Japanese, blank and rotated pages.

Each prints one line of UTF-8 JSON on stdout after every check passed, or
nothing on stdout and fixed text on stderr. The process reads argv and one
file. It never reads stdin or the environment, never writes a file, never
starts a process or thread, never opens a socket.

Owned files: `odin/pdfcli/` and the new thin `odin/cmd/noko/main.odin`.
`odin/pdfcli` imports only `odin/cliargs`, Odin `base:`/`core:` packages and
Darwin system frameworks. It does not import `aicli`, `adapter` or Miko.

### 1.1 Role comparison with Rust (3c7ee38)

Reference read: `bins/noko-pdf-reader`, `bins/noko-pdf`,
`crates/plugins/pdf/{cli,cli-full,core,read}/src`.

| Rust `noko-pdf-reader` / `noko-pdf` | `noko pdf` |
| --- | --- |
| 21 operations, 11 of them writes, tier check at run time | 3 read operations. Write names are not commands; `--output`, `--output-dir`, `--in-place`, `--force` are unknown options |
| `lopdf` parser in a re-executed worker child (`__pdf-worker`), base64 request on stdin, 64 MiB thread stack, `catch_unwind` | Darwin CoreGraphics (document, geometry) and PDFKit (text) in process. No child, no worker, no thread |
| `--timeout-ms` (default 30 s) enforced by the supervisor | No deadline. Parser CPU is unbounded (section 12) |
| Nine `--max-*` options, each up to a cap (input up to 1 GiB) | Fixed caps (section 9). One option, `--max-text-bytes`, which only lowers or raises the text budget within 1 ..= 16 MiB |
| `lopdf` decompression budgets (`max-stream-bytes`, `max-decompressed-bytes`, `max-objects`) | None. Native decompression and object memory are outside the byte caps (section 12) |
| `--password-file`, `--password-stdin`, `/dev/fd/N` passwords, `decrypt`, `encrypt` | No password input exists. Any encrypted document is rejected, also when the empty password would unlock it |
| `--repair` (xref reconstruction) | No option. CoreGraphics applies its own tolerance; the design neither requests nor reports repair |
| Plugin mode from `NOKO_PLUGIN_ID`, `workflow-read`/`workflow-write` envelopes on stdin | The environment and stdin are never read |
| Several inputs (`merge`), path resolved under an opened parent root, symlink leaf refused in plugin mode | Exactly one FILE. A symlink leaf, FIFO, device or directory is refused (exit 3); a socket cannot be opened (exit 7). Parent directories may be symlinks |
| Hand-rolled argv loop: unknown `--x` consumes the next argument, `--help` anywhere wins, any value not starting with `--` is accepted | `cliargs.parse` with a per-command table: unknown, duplicate, missing and flag-like values are errors; help only after an error-free scan |
| `--pages`: `a`, `a-b`, `a-`; `u32` parse; duplicates silently dropped; checked after load; whole list expanded into a `Vec` | Same three forms, at most 6 digits and 32 items, overlap is an error before I/O, never expanded into memory (section 6) |
| `info`: page count, version, `encrypted`, every Info dictionary string, producer, creator, XMP packet | Page count and version only. No document string is printed by `info` or `pages` |
| `pages`: media box, crop box, width, height, rotate as `f64` | Displayed width and height in points with at most three decimals, rotation in {0, 90, 180, 270} |
| `text`: per-page text, `truncated`, per-page `error` string, stops after the cap | Per-page text, `truncated`; a native failure fails the command, pages after the cut page are omitted |
| JSON envelope with sorted keys, `--pretty`, errors as JSON on stderr carrying messages | Fixed key order, compact, no `--pretty`; errors are fixed literals on stderr |
| Exit 2 usage, 3 policy, 4 invalid, 5 limit, 6 password, 7 I/O, 8 internal | Same numbers for 2 to 7; internal and output failures are 1 (section 11) |
| `--version` per tool | `noko --version` stays with `aicli`; `noko pdf --version` is an unknown option |

Dropped with nothing hidden behind a flag: `outline`, `attachments`,
`images`, `extract-attachments`, `extract-images`, `validate`, every write
operation, workflows, plugin mode, passwords, repair, OCR, URLs.

### 1.2 Document import context (Riela `KaibaDocumentImport.swift`)

Riela accepts a document only when it is a regular file, non-empty and at
most 8 MiB, and states that OCR must run elsewhere. This design keeps the same
three file checks with a 64 MiB cap and the same position on OCR: a scanned
page has no text layer and yields `"text":""`. Riela resolves symlinks and
checks a configured root; `noko pdf` has no root and refuses a symlink leaf.

## 2. Layout and dependencies

```
odin/pdfcli/
  types.odin          enums, caps, exit table, messages            pure
  select.odin         --pages parser and resolver                  pure
  decide.odin         routing, option tables, argv decoding        pure
  machine.odin        transitions and counters                     pure
  utf.odin            bounded UTF-16 to UTF-8                      pure
  json.odin           JSON writer, string escaping, milli numbers  pure, allocates through `a`
  geometry.odin       box choice, rotation, milli rounding         pure
  run.odin            effect shell `execute` over `Host`
  host_darwin.odin    real Host: file snapshot, write, process_main   #+build darwin
  native_darwin.odin  private CoreFoundation/CoreGraphics/PDFKit bindings   #+build darwin, #+private
  pdfcli_test.odin    package tests
  pdfcli.qnt          model, invariant `safe`, `*_run` scenarios
  proofs/Pdfcli.lean  review-owned
  replay/main.odin    ITF replay, imports ../../../vendor/raven/quint-odin
  tests/check.py      executable tests, one absolute binary path
  tests/*.itf.json    minimized regressions only
  tests/invalid/      decode-fault traces
odin/cmd/noko/main.odin
```

One package: the pure files and the Darwin host share `Machine`, `Request` and
`Host`, and the only consumer is the macOS binary. A split would remove no
import from any consumer (the replay is built on macOS as well). The pure files
import nothing native, so `odin check odin/pdfcli -no-entry-point` on Darwin is
the single check target.

Dependency rules for the coordinator's `deps.py` runs:

- `odin/pdfcli`: require `odin/cliargs`; forbid `odin/aicli`, `odin/adapter`,
  `vendor/miko`.
- `odin/cmd/noko`: require `odin/aicli`, `odin/pdfcli`, `odin/cliargs`.

Generated traces, fixtures and binaries go under `.raven/noko-pdfcli/`.

### 2.1 `odin/cmd/noko/main.odin`

```
main:
  args = os.args
  if len(args) >= 2 and args[1] == "pdf":            // byte-exact
      exit(pdfcli.process_main(args[2:]))
  code = aicli.process_main(args)                    // unchanged delegation
  if code == 0:
      items: [aicli.RUN_ITEMS]cliargs.Item
      tail := args[1:] if len(args) > 0 else nil     // R9: never slice an empty argv
      if aicli.decide(tail, items[:]).kind == .Help:
          if !pdfcli.write_all(.Out, DISCOVERY):
              _ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
              code = 1
  exit(code)
```

`DISCOVERY` is one constant in `main.odin`:

```
\nmore commands:\n  noko pdf --help    read-only local PDF inspection (info, pages, text)\n
```

Reason for the suffix form: `odin/aicli/tests/check.py` requires that
`noko --help`, `-h`, `ai --help` and `ai run --help` exit 0 with empty stderr,
start with `noko ai run:` and are byte-identical to each other, and `aicli` may
not change. `aicli.decide` is public, pure and allocation-free, so the
entrypoint asks it whether the invocation was a help request and appends the
same suffix at every help level. Every other `aicli` invocation, including
`ai run`, `--version`, usage errors and a help whose stdout write failed
(exit 1), passes through with no added byte. `noko pdf ...` never reaches
`aicli`. Before this change `noko pdf` was `unknown command` in `aicli`; no
existing test names it.

## 3. Syntax

```
noko pdf info  FILE
noko pdf pages [--pages SPEC] FILE
noko pdf text  [--pages SPEC] [--max-text-bytes N] FILE
noko pdf --help | noko pdf -h | noko pdf CMD --help
```

`pdfcli.process_main(tail)` receives the arguments after `pdf`. Strings are
bytes; nothing is trimmed or case-folded.

### 3.1 Routing

1. `tail[0]` is exactly `info`, `pages` or `text`: parse `tail[1:]` with that
   command's table and `max_positionals = 1`. Offset 1 (R1: the offset is the
   index in `tail` of the first parsed argument).
2. Otherwise, if `tail` is non-empty and `cliargs.classify(tail[0])` is
   `Positional`: `Unknown_Command`. Nothing else is scanned. This is the
   refusal of `merge`, `split`, `rotate`, `decrypt` and every other name.
3. Otherwise parse `tail` with the empty table and `max_positionals = 0`
   (offset 0): `Help` gives help, `Reject` gives `Syntax`, `Dispatch` gives
   `Command_Required`.

The item buffer passed to `decide` has `PDF_ITEMS :: 3` entries (at most two
value options and one positional); a shorter buffer is a caller error that
`cliargs` reports as `Too_Many_Items`.

### 3.2 Option tables

| Command | Options (none repeatable) |
| --- | --- |
| `info` | none |
| `pages` | `pages` (Value) |
| `text` | `pages` (Value), `max-text-bytes` (Value) |

All three use `remote = {}`, so `--remote` and `--all-remotes` are
`Remote_Unsupported`. `--help` and `-h` are reserved by `cliargs` and return
help only after an error-free scan of the whole tail. A value may be attached
(`--pages=1-3`) or separate; a separate value that starts with `-` is
`Flag_Like_Value`. `--pages` on `info` is `Unknown_Option`.

### 3.3 FILE

FILE is the single operand: the count of positional items plus the count of
arguments after `--` must be exactly one. `--` allows a name that starts with
`-`. Because the command tables use `max_positionals = 1`, a second positional
before `--` (`info a b`) is the cliargs fault `Unexpected_Positional`
(`Syntax`, with its argument number); `File_Arity` arises only with operands
after `--` (`info a -- b`, `info -- a b`) (R2). FILE is passed to `open(2)` as given, relative to the working directory.
It is refused from argv alone when it is empty, is exactly `-`, is longer than
1023 bytes, contains a NUL byte, or has a URL prefix:
`ALPHA *(ALPHA / DIGIT / "+" / "-" / ".") "://"`. A local path of that shape
can be written with a leading `./`.

### 3.4 `--max-text-bytes N`

1 to 8 ASCII digits, no leading zero, no sign, value 1 ..= 16 777 216.
Default 1 048 576. It bounds the sum of the UTF-8 byte lengths of the emitted
`text` values before JSON escaping.

## 4. Types and API

```odin
MAX_INPUT_BYTES     :: 64 << 20      // file snapshot
MAX_PATH_BYTES      :: 1023
MAX_DOC_PAGES       :: 100_000       // accepted document page count
MAX_SELECTED_PAGES  :: 10_000        // pages one command may report
MAX_SPEC_BYTES      :: 512
MAX_SPEC_ITEMS      :: 32
MAX_PAGE_DIGITS     :: 6
DEFAULT_TEXT_BYTES  :: 1 << 20
MAX_TEXT_BYTES      :: 16 << 20
MAX_DIMENSION_MILLI :: 1_000_000_000 // 1 000 000 pt
HEADER_WINDOW       :: 1024
ARG_BASE            :: 1             // "pdf" precedes the tail

Command :: enum u8 { None = 0, Info, Pages, Text }

Range :: struct { first, last: u32 }      // last == 0: open end ("N-")
Selection :: struct {
    all:   bool,                          // no --pages
    count: u8,                            // items used, 1 ..= MAX_SPEC_ITEMS when !all
    items: [MAX_SPEC_ITEMS]Range,         // in the order written
}
Resolved :: struct { count: u8, items: [MAX_SPEC_ITEMS]Range, total: u32 }  // closed, 1 ..= page_count

Request :: struct {                       // valid only when kind == .Run
    command:        Command,
    path:           string,               // borrowed from argv
    selection:      Selection,
    max_text_bytes: u64,
}
Decision_Kind :: enum u8 { Usage = 0, Help, Run }
Decision :: struct { kind: Decision_Kind, stop: Stop, diag: cliargs.Diagnostic, offset: i32, request: Request }

Phase :: enum u8 { Start, Need_Input, Loaded, Ready, Report, Done }
Stdout_Kind :: enum u8 { None = 0, Help, Result }

Machine :: struct {
    phase:        Phase,
    stop:         Stop,
    command:      Command,
    stdout:       Stdout_Kind,
    opens:        u8,     // accepted snapshot reports, at most 1
    loads:        u8,     // accepted native load reports, at most 1
    publications: u8,     // accepted written reports that carried a stdout kind, at most 1
    faults:       u8,     // refused calls, saturating at 255
    page_count:   u32,    // 0 before a successful load
    selected:     u32,    // 0 for info and before Ready
    selection:    Selection,
    resolved:     Resolved,
}
```

Pure procedures (all `"contextless"` except the JSON writer):

```odin
decide           :: proc(tail: []string, buf: []cliargs.Item) -> Decision
parse_pages      :: proc(spec: string) -> (Selection, Stop)        // None, Pages_Invalid, Pages_Duplicate
resolve          :: proc(sel: Selection, page_count: u32) -> (Resolved, Stop)  // None, Page_Out_Of_Range, Selection_Too_Large
selected_page    :: proc(r: Resolved, k: u32) -> (page: u32, ok: bool)         // k-th page in output order
parse_text_limit :: proc(s: string) -> (u64, bool)
has_pdf_header   :: proc(bytes: []u8) -> bool                       // "%PDF-" starting within the first 1024 bytes
take_utf8        :: proc(units: []u16, room: u64, dst: []u8) -> (n: int, used: int, cut: bool)
page_geometry    :: proc(crop, media: Rect, angle: i32) -> (Geometry, bool)
exit_code        :: proc(s: Stop) -> int
stop_message     :: proc(s: Stop) -> string

machine_init     :: proc() -> Machine
machine_decide   :: proc(m: ^Machine, d: Decision) -> bool
machine_snapshot :: proc(m: ^Machine, status: Snapshot_Status, bytes: u64, header: bool) -> bool
machine_loaded   :: proc(m: ^Machine, status: Load_Status, page_count: u64) -> bool
machine_rendered :: proc(m: ^Machine, status: Render_Status) -> bool
machine_written  :: proc(m: ^Machine, stdout_ok: bool) -> bool
machine_exit     :: proc(m: ^Machine) -> (code: int, done: bool)
```

Effect API: `execute(tail, host, a) -> int`, `process_main(tail) -> int`
(Darwin), `write_all(stream, data) -> bool` (Darwin, for the entrypoint).

Overflow: a page number has at most 6 digits, so its value is below 10^6 and
fits `u32` without a checked multiply. `Resolved.total` is a sum of disjoint
ranges inside 1 ..= 100 000, at most 100 000. Byte counts are `u64`. Lengths
passed to native calls are checked against the caps first.

## 5. Validation order

`decide` returns the first failing row. It allocates nothing and performs no
effect. Rows 1 to 12 are the usage stops (exit 2).

| # | Condition | Stop |
| --- | --- | --- |
| 1 | routing rule 3 dispatches | `Command_Required` |
| 2 | routing rule 2 | `Unknown_Command` |
| 3 | `cliargs.parse` rejects | `Syntax` (code and argument number) |
| - | `cliargs.parse` returns help | help, exit 0 |
| 4 | operands == 0 | `File_Required` |
| 5 | operands > 1 | `File_Arity` |
| 6 | FILE empty or contains NUL | `File_Invalid` |
| 7 | FILE is `-` | `File_Stdin` |
| 8 | FILE longer than 1023 bytes | `File_Too_Long` |
| 9 | FILE has a URL prefix | `File_Url` |
| 10 | `--pages` value fails the grammar of section 6 | `Pages_Invalid` |
| 11 | two items of `--pages` share a page | `Pages_Duplicate` |
| 12 | `--max-text-bytes` value invalid | `Max_Text_Invalid` |

After a `Run` decision, in this order (section 7 gives the effects):

| # | Condition | Stop | Exit |
| --- | --- | --- | --- |
| 13 | `open` fails (other than a symlink leaf) or `fstat` fails | `Open_Failed` | 7 |
| 14 | symlink leaf, or not a regular file | `Not_Regular` | 3 |
| 15 | size 0 | `Input_Empty` | 4 |
| 16 | size > 67 108 864 | `Input_Too_Large` | 5 |
| 17 | buffer allocation fails | `No_Memory` | 1 |
| 18 | `read` fails | `Read_Failed` | 7 |
| 19 | bytes read differ from the `fstat` size | `Input_Changed` | 7 |
| 20 | no `%PDF-` within the first 1024 bytes | `Invalid_Pdf` | 4 |
| 21 | native object creation fails for lack of memory | `No_Memory` | 1 |
| 22 | CoreGraphics returns no document | `Invalid_Pdf` | 4 |
| 23 | document is encrypted | `Encrypted` | 6 |
| 24 | version outside 0 ..= 99 for major or minor; page count 0; for `text`: PDFKit document absent, locked, or page count differs | `Invalid_Pdf` | 4 |
| 25 | page count > 100 000 | `Too_Many_Pages` | 5 |
| 26 | a selected page > page count | `Page_Out_Of_Range` | 2 |
| 27 | selected pages > 10 000 | `Selection_Too_Large` | 5 |
| 28 | `pages`: a selected page has unusable geometry | `Geometry_Invalid` | 4 |
| 29 | a selected page object is missing | `Native_Failed` | 1 |
| 30 | output or text buffer allocation fails | `No_Memory` | 1 |
| 31 | stdout write fails | `Output_Failed` | 1 |

A refused or out-of-order machine call yields `Internal` (exit 1) through the
`done == false` path of `machine_exit`.

## 6. Page selection

```
SPEC = ITEM *("," ITEM)
ITEM = NUM / NUM "-" NUM / NUM "-"
NUM  = %x31-39 *5DIGIT             ; 1 to 6 digits, no leading zero
```

`parse_pages` (before any I/O):

- `Pages_Invalid` when: SPEC is empty or longer than 512 bytes; any byte is
  not a digit, `-` or `,`; an item is empty (leading, trailing or doubled
  comma); a number is empty, has a leading zero or more than 6 digits; a
  number is 0 or greater than 100 000; an item has two `-`; `first > last`;
  there are more than 32 items. No whitespace, sign or `..` form is accepted.
- `Pages_Duplicate` when two items intersect, where `N-` is taken as
  `N ..= 100 000`. So `2,2`, `1-3,3`, `5-,7` and `1-3,2-` are errors and
  `5-,3` is accepted. `Pages_Invalid` is reported before `Pages_Duplicate`
  (all items are checked for form first).

Duplicate semantics: a page may be named once. Overlap is never merged,
dropped or repeated; it is rejected with exit 2 before the file is opened.

`resolve(sel, page_count)` (after load, `1 <= page_count <= 100 000`):

- `all`: one item `1 ..= page_count`.
- Otherwise each `N-` becomes `N ..= page_count`. If any item has
  `first > page_count` or a closed `last > page_count`:
  `Page_Out_Of_Range`.
- `total` is the sum of item lengths. `total > 10 000`:
  `Selection_Too_Large` (this includes the default selection of a document
  with more than 10 000 pages; the user names a range).

Output order is the order written: `3,1` reports page 3 then page 1. The
selection is never expanded into an array; the shell iterates with
`selected_page(r, k)` for `k` in `0 ..< total`. For `info` the selection is
unused and `selected` stays 0.

## 7. Effects and ownership

`execute` is the only effect sequence. Every branch is taken on a machine
result. `Host` holds procedures so package tests script it.

```odin
Host :: struct {
    ctx:      rawptr,
    snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot,
    load:     proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts),
    geometry: proc(ctx: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool),
    text:     proc(ctx: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units,
    close:    proc(ctx: rawptr, doc: ^Doc),
    write:    proc(ctx: rawptr, stream: Stream, data: string) -> bool,   // all bytes or false
}
Snapshot   :: struct { status: Snapshot_Status, bytes: []u8 }             // bytes owned by `a` when status == .Ok
Doc_Facts  :: struct { status: Load_Status, page_count: u64, major, minor: i32 }
Page_Units :: struct { status: Text_Status, units: []u16, total_units: u64 } // units owned by `a`
```

Sequence:

1. `d = decide(tail, items)`; `machine_decide(&m, d)`. Help and every usage
   stop go to `Report` with no host call other than `write`.
2. `Need_Input`: `snap = host.snapshot(path, a)`;
   `machine_snapshot(&m, snap.status, len(snap.bytes), has_pdf_header(snap.bytes))`.
3. `Loaded`: `doc, facts = host.load(snap.bytes, command == .Text)`; the
   snapshot buffer is deleted immediately after `load` returns, whatever the
   result; `machine_loaded(&m, facts.status, facts.page_count)` resolves the
   selection. When `snap.status == .Ok` but `machine_snapshot` did not move
   to `Loaded` (no header, bytes out of range), `load` is not called and the
   buffer is deleted right after `machine_snapshot` (R5). So the snapshot
   buffer is deleted exactly once exactly when `snapshot` returned `.Ok`, and
   before any `geometry` or `text` call.
4. `Ready`: the shell builds the whole JSON line in one `[dynamic]u8` owned by
   `a` (section 8), calling `host.geometry` or `host.text` per selected page,
   then `machine_rendered(&m, status)`.
5. `host.close(&doc)` exactly once exactly when `load` returned `.Ok` (the
   only status with a document), after the last page call and before any
   write (R5).
6. `Report`: if `m.stdout != .None`, one `host.write(.Out, ...)` of the help
   text or the finished line. `machine_written(&m, ok)` is then called exactly
   once in every case, with the write result, or `true` when nothing was
   written to stdout (R3: otherwise a usage stop never reaches `Done`). Then,
   for a nonzero exit, the stderr lines of section 10.
7. Buffers are deleted; `machine_exit` gives the code.

Nothing reaches stdout before step 6, so no partial result is published
before validation completes. A failed or interrupted `write` can still leave a
prefix on stdout; that case is `Output_Failed`, exit 1.

### 7.1 File snapshot (`host_darwin.odin`)

- The path is copied into a 1024-byte stack buffer with a terminating NUL.
- `open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_NOCTTY | O_CLOEXEC)`.
  `O_NONBLOCK` makes opening a FIFO return at once; `O_NOCTTY` prevents
  acquiring a terminal; `O_NOFOLLOW` fails with `ELOOP` on a symlink leaf,
  which maps to `Not_Regular`. `EINTR` is retried.
- `fstat` on the descriptor decides: only `S_IFREG` continues. For any other
  type the descriptor is closed without a single `read`.
- Size 0 and size above the cap stop here, before any allocation or read.
- One buffer of `size + 1` bytes from `a`. `read` in chunks of at most 1 MiB
  until the buffer is full or end of file. A total different from `size`
  (shorter, or the extra byte was filled) is `Input_Changed`. So at most
  `MAX_INPUT_BYTES + 1` bytes are ever read, whatever the file does.
- The descriptor is closed before `snapshot` returns on every path. The file
  is read once; later stages use only the snapshot.

No `lstat`, `realpath`, directory listing, `mmap` or extended attribute call
is made. A path such as `/dev/fd/N` that refers to a regular file is a regular
file to `fstat` and is accepted; one that refers to a pipe or terminal is
`Not_Regular`.

### 7.2 Native boundary (`native_darwin.odin`, private)

Bindings, all public system API, no private selector, no C shim:

- CoreFoundation: `CFDataCreate`, `CFRelease`.
- CoreGraphics: `CGDataProviderCreateWithCFData`, `CGDataProviderRelease`,
  `CGPDFDocumentCreateWithProvider`, `CGPDFDocumentRelease`,
  `CGPDFDocumentIsEncrypted`, `CGPDFDocumentGetVersion`,
  `CGPDFDocumentGetNumberOfPages`, `CGPDFDocumentGetPage`,
  `CGPDFPageGetBoxRect`, `CGPDFPageGetRotationAngle`.
- PDFKit through `intrinsics.objc_send`: `PDFDocument` `alloc`,
  `initWithData:`, `isLocked`, `pageCount`, `pageAtIndex:`, `release`;
  `PDFPage` `string`; `NSString` `length`, `getCharacters:range:`.
- libc: `open`, `fstat`, `read`, `write`, `close`, `sigaction` (SIGPIPE
  ignored in `process_main`, so a closed stdout is a write error, not a
  signal death). Through `core:sys/posix` if its Darwin surface is confirmed
  by the implementer, otherwise declared against `system:c` as
  `aicli/host_darwin.odin` does. Either choice is inside this contract.

Not bound and therefore unreachable: `CGPDFDocumentUnlockWithPassword`,
`unlockWithPassword:`, any drawing or bitmap context, the content-stream
scanner, document attributes, outline, annotations, `writeToFile:`,
`dataRepresentation`, NSURL, Vision. No selector returns a struct, so
`objc_msgSend_stret` is never needed.

ABI: `NSUInteger` and `size_t` are 64-bit, `CGFloat` is `f64`, `CGRect` is
returned by value from C functions only, `CGPDFDocumentGetVersion` writes two
C `int`. Only the architecture the gate runs on is verified.

`Doc` is one owning value: `{ data, provider, cg, kit }`. `load`:

1. `data = CFDataCreate(nil, bytes)`. This copies; the caller's snapshot is
   then freed (step 3 above), so the peak is two copies for a moment and one
   afterwards.
2. `provider`, then `cg = CGPDFDocumentCreateWithProvider(provider)`. Nil is
   `Invalid`.
3. `CGPDFDocumentIsEncrypted(cg)` is `Encrypted`. No unlock is attempted.
4. Version and page count are read.
5. Only when `want_text`: `kit = [[PDFDocument alloc] initWithData:data]`.
   Nil, `isLocked`, or `pageCount` different from the CoreGraphics count is
   `Invalid`. `info` and `pages` never create a PDFKit object.

On any non-`Ok` status `load` releases what it created and returns a zero
`Doc`. `close` releases in the order `kit`, `cg`, `provider`, `data`, clears
the handle and tolerates a zero handle. Pages from `CGPDFDocumentGetPage` and
`pageAtIndex:` are borrowed and never released. Every native call runs inside
`NS.scoped_autoreleasepool()`; `text` copies the UTF-16 units out before its
pool drains.

`host.text(doc, page, max_units, a)`: page absent is `Missing`. `string` nil or
of length 0 gives zero units (a blank page is not an error). Otherwise it
copies `min(length, max_units)` units into a buffer from `a` and reports
`total_units = length`. The shell passes `max_units = room + 2` where `room`
is the remaining text budget, so the copy is at most `MAX_TEXT_BYTES + 2`
units.

`host.geometry` returns the two raw box rectangles and the raw angle. All
arithmetic on them is in `page_geometry` (pure).

## 8. Output

stdout is exactly one line: a JSON object, then LF. Keys appear in the order
shown. No other whitespace. Numbers are decimal without exponent.

```
{"schema":"noko.pdf.info/1","pageCount":4,"version":"1.7"}
{"schema":"noko.pdf.pages/1","pageCount":4,"selected":2,"pages":[{"page":1,"width":160,"height":100,"rotation":0},{"page":2,"width":100,"height":160,"rotation":90}]}
{"schema":"noko.pdf.text/1","pageCount":4,"selected":3,"maxTextBytes":1048576,"textBytes":23,"truncated":false,"pages":[{"page":1,"bytes":23,"truncated":false,"text":"Noko 2026\n日本語 \"q\""},{"page":2,"bytes":0,"truncated":false,"text":""},{"page":3,"bytes":0,"truncated":false,"text":""}]}
```

- `version` is `major "." minor` as decimal integers from
  `CGPDFDocumentGetVersion`. It is the only string in `info` and consists of
  digits and one dot.
- `selected` is `Resolved.total`. In `text`, `pages` can be shorter than
  `selected` only when `truncated` is true.

### 8.1 Geometry

`page_geometry(crop, media, angle)`:

1. A rectangle is usable when origin and size are finite, width and height
   are positive, and the far corners are finite.
2. Effective box: the intersection of crop and media when both are usable and
   the intersection has positive area, otherwise media. Media unusable: fail.
3. Rotation: `((angle mod 360) + 360) mod 360`; not a multiple of 90: fail.
4. Displayed size: box width and height, exchanged for 90 and 270.
5. Each dimension `x` must satisfy `0 < x <= 1 000 000`;
   `milli = floor(x * 1000 + 0.5)`; `milli == 0`: fail.

JSON form of `milli`: the integer part `milli / 1000`; if `milli % 1000 != 0`,
a dot and the three-digit fraction with trailing zeros removed. `160000` is
`160`, `595276` is `595.276`, `841890` is `841.89`, `1` is `0.001`.

### 8.2 Text

Per selected page in order, with `room` starting at `max_text_bytes`:

1. `u = host.text(doc, page, room + 2, a)`.
2. `n, used, cut = take_utf8(u.units, room, dst)`: transcodes whole scalars
   from the front while the UTF-8 length stays within `room`. A valid
   surrogate pair is one 4-byte scalar. A lone surrogate becomes U+FFFD
   (3 bytes). `cut` is true when a scalar was left over.
3. The page is `truncated` when `cut` or `u.total_units > len(u.units)`.
4. The page object is appended with `bytes = n`; `room -= n`.
5. After a truncated page the loop stops; later pages are omitted and the
   top-level `truncated` is true. `textBytes` is the sum of `bytes`.

The text is PDFKit's page string. It is not trimmed, normalized or reordered.
An empty page string yields `"bytes":0,"truncated":false,"text":""` even when
`room` is 0.

### 8.3 String escaping

Input is the valid UTF-8 produced by `take_utf8`. Byte by byte:

| Input | Output |
| --- | --- |
| `"` | `\"` |
| `\` | `\\` |
| U+0008, U+000C, U+000A, U+000D, U+0009 | `\b`, `\f`, `\n`, `\r`, `\t` |
| other U+0000 ..= U+001F, and U+007F | `\u00XX`, lowercase hex |
| U+2028, U+2029 | ` `, ` ` |
| everything else | the UTF-8 bytes unchanged |

`/` is not escaped. Japanese text is emitted as UTF-8, not as `\u` escapes.
The line therefore contains exactly one LF, the last byte.

Output buffer bound: `256 + 96 * selected + 6 * max_text_bytes` bytes for
`text`, `256 + 96 * selected` for `pages`, 256 for `info`. The writer refuses
to grow past the bound (`Internal`); the buffer grows on demand, so a small
document allocates little.

## 9. Limits

| Limit | Value | Enforced |
| --- | --- | --- |
| FILE length | 1023 bytes | argv |
| `--pages` length, items, digits | 512 bytes, 32, 6 | argv |
| input file | 64 MiB | `fstat` before read; read bounded by `size + 1` |
| document pages | 100 000 | after load |
| selected pages | 10 000 | after load |
| text budget | default 1 MiB, 1 ..= 16 MiB | per scalar |
| page dimension | 1 000 000 pt | per page |
| own allocations | snapshot `size + 1`; per page `2 * (room + 2)` bytes of UTF-16; output bound of 8.3 | by construction |

## 10. Diagnostics and privacy

stderr is empty on exit 0. Otherwise:

- Usage stops: `noko: usage: MESSAGE\n` then `noko: try 'noko pdf --help'\n`.
  For `Syntax`, MESSAGE is `cliargs.message(code)`, optionally `: --NAME`
  where NAME comes from the static option table or the reserved names, then
  ` (argument K)` with `K = diag.arg_index + offset + ARG_BASE + 1`, the
  position after `noko` (`noko` is 0, `pdf` is 1). With the offsets of 3.1
  (R1): `noko pdf info --bogus` gives argument 3, `noko pdf --bogus` gives
  argument 2, `noko pdf info a b` gives argument 4.
- Every other stop: `noko: error: MESSAGE\n`.

MESSAGE is one literal per stop. Only static text and the decimal argument
number are formatted. No argv byte, path, file size, errno, page text,
document string or native error text appears on stderr, and no path or
argument appears on stdout. Help is one constant text for every pdf level,
starting with `noko pdf:`; it lists the three commands, the two options, the
`--pages` grammar and duplicate rule, the caps of section 9, the exit codes
and the sentence that encrypted documents, URLs and standard input are
refused.

Messages:

| Stop | Message |
| --- | --- |
| `Command_Required` | `a pdf command is required: info, pages or text` |
| `Unknown_Command` | `unknown pdf command` |
| `File_Required` | `a file is required` |
| `File_Arity` | `exactly one file must be named` |
| `File_Invalid` | `the file name is not usable` |
| `File_Stdin` | `standard input is not supported; name a local file` |
| `File_Too_Long` | `the file name is longer than 1023 bytes` |
| `File_Url` | `URLs are not supported; name a local file` |
| `Pages_Invalid` | `--pages must be a list such as 1,3-5,8- with pages 1 to 100000` |
| `Pages_Duplicate` | `--pages names a page more than once` |
| `Max_Text_Invalid` | `--max-text-bytes must be 1 to 16777216` |
| `Open_Failed` | `the file could not be opened` |
| `Not_Regular` | `not a regular file` |
| `Input_Empty` | `the file is empty` |
| `Input_Too_Large` | `the file is larger than 67108864 bytes` |
| `Read_Failed` | `reading the file failed` |
| `Input_Changed` | `the file changed while it was read` |
| `Invalid_Pdf` | `not a readable PDF document` |
| `Encrypted` | `encrypted documents are not supported` |
| `Too_Many_Pages` | `the document has more than 100000 pages` |
| `Page_Out_Of_Range` | `--pages names a page beyond the last page` |
| `Selection_Too_Large` | `more than 10000 pages selected; use --pages` |
| `Geometry_Invalid` | `a selected page has no usable size` |
| `Native_Failed` | `the system PDF library failed` |
| `No_Memory` | `out of memory` |
| `Output_Failed` | `writing the result failed` |
| `Internal` | `internal error` |

## 11. Exit codes

`exit_code` is a total function of `Stop`.

| Exit | Stops |
| --- | --- |
| 0 | `Help`, `Completed` |
| 1 | `None`, `No_Memory`, `Native_Failed`, `Output_Failed`, `Internal` |
| 2 | the twelve usage stops of section 5, `Page_Out_Of_Range` |
| 3 | `Not_Regular` |
| 4 | `Input_Empty`, `Invalid_Pdf`, `Geometry_Invalid` |
| 5 | `Input_Too_Large`, `Too_Many_Pages`, `Selection_Too_Large` |
| 6 | `Encrypted` |
| 7 | `Open_Failed`, `Read_Failed`, `Input_Changed` |

The same argv and the same file bytes give the same stop, with one stated
exception: rows 17, 21, 29 and 30 depend on memory and on the system library.

## 12. Limits stated honestly

- CPU: there is no deadline, worker or watchdog. A crafted PDF can keep
  CoreGraphics or PDFKit busy for an unbounded time. The process installs no
  signal handler, so SIGINT and SIGTERM end it by default action with nothing
  on stdout (all output is written at the end).
- Memory: the caps of section 9 bound this package's allocations only.
  Allocations inside CoreGraphics and PDFKit (decompressed streams, fonts, the
  whole page string before the bounded copy) are private to the frameworks and
  are not bounded by any cap here.
- Parser defects: the system parser runs in this process without a sandbox
  profile. A crash in it ends the process with a signal status, not with one
  of the exit codes above.
- Text content, order and spacing are what PDFKit returns for the installed
  macOS. They can differ between macOS releases. Tests assert tokens, not
  whole page strings.
- Version is what `CGPDFDocumentGetVersion` reports; this design does not
  claim how a catalog `/Version` entry is treated.
- A file on a network mount is read like any other file; the mount type is
  not inspected, and a stalled mount stalls `read`.
- `Input_Changed` detects a size change during the read, not a same-size
  rewrite.
- No OCR: a page without a text layer has empty text.

## 13. Machine

| Call | Accepted in | Effect |
| --- | --- | --- |
| `machine_decide(d)` | `Start` | `Help`: `Report`, stop `Help`, stdout `Help`. `Usage`: `Report` with `d.stop` if it is a usage stop, else `Internal`. `Run`: `Need_Input` with command and selection copied; a `Run` with command `None`, `max_text_bytes` outside 1 ..= 16 777 216, or a selection that fails `sel_ok` is `Internal` (R4). `sel_ok`: for `info` the selection is `all`; for `pages`/`text` it is `all`, or 1 ..= 32 items, each with `1 <= first`, a closed `last` with `first <= last <= 100 000` or an open end with `first <= 100 000`, pairwise disjoint with open ends read as 100 000 |
| `machine_snapshot(status, bytes, header)` | `Need_Input` | `opens += 1`. `Ok` with `1 <= bytes <= MAX_INPUT_BYTES` and `header`: `Loaded`. `Ok` without header: `Invalid_Pdf`. `Ok` with bytes out of range: `Internal`. Other statuses map to rows 13 to 19 |
| `machine_loaded(status, page_count)` | `Loaded` | `loads += 1`. `Invalid`, `Encrypted`, `No_Memory` map to rows 21 to 24. `Ok`: count 0 is `Invalid_Pdf`; above 100 000 is `Too_Many_Pages`; `info`: `Ready` with `page_count` set and `selected = 0`; otherwise `resolve` decides `Page_Out_Of_Range`, `Selection_Too_Large` or `Ready` with `page_count`, `selected`, `resolved` set |
| `machine_rendered(status)` | `Ready` | `Ok`: `Report`, stop `Completed`, stdout `Result`. Otherwise rows 28 to 30 with stdout `None` |
| `machine_written(ok)` | `Report` | called once in every `Report` (R3). If `stdout != None`: `publications += 1`, and `!ok` sets `Output_Failed`; with `stdout == None`, `ok` is ignored. `Done` |
| `machine_exit` | `Done` | `exit_code(stop)`; in any other phase `(1, false)` |

A call in any other phase returns false and changes only `faults`. Counters
are incremented, never assigned, so their bounds follow from the phase order.

## 14. Invariants (model `pdfcli.qnt`, invariant `safe`)

The model is written from sections 3 to 13, not from the Odin code. One
operation per step; the post-state records `op` and every input in `inp`.

A command line is a record of facts:

```
Cmd = { route: "info" | "pages" | "text" | "top" | "other",
        fault: str,            // "None" or one syntax fault with a fixed cliargs code
        help: bool,
        file: str,             // "ok" | "missing" | "two" | "empty" | "dash" | "long" | "url" | "marker" | "afterTerm"
        hasPages: bool,
        spec: List[{ lo: int, hi: int }],   // hi == 0: open end; rendered by the replay as "lo-hi", "lo-" or "lo" (lo == hi)
        specForm: str,         // "ok" | "leadingZero" | "empty" | "trailingComma" | "space" | "sevenDigits"
        maxText: int }         // 0 absent, 1 valid (the model's table gives the value), 2 invalid
```

`file == "two"` is rendered as `-- /tmp/a.pdf /tmp/b.pdf` and expects
`File_Arity`; a second positional before `--` is the fault `stray`
(`Unexpected_Positional`) (R2).

Faults: `unknown`, `output` (`--output x`), `duplicate`, `remote`,
`allRemotes`, `missingValue`, `flagLike`, `helpValue`, `stray`,
`pagesOnInfo`. The model computes the expected decision with the order of
section 5 and its own interval arithmetic for `spec`.

Operations, each enabled in every phase so refusals are explored: `init`,
`decide(cmd)`, `snapshot(status, bytes, header)`, `loaded(status, pageCount)`,
`rendered(status)`, `written(ok)`, `reset` (a new process). `bytes` and
`pageCount` range over small values plus the boundaries 0, 1, 67 108 864,
67 108 865, 10 000, 10 001, 100 000, 100 001.

State compared by the replay: `phase`, `stop`, `exitCode` (-1 before `Done`),
`stdout`, `command`, `opens`, `loads`, `publications`, `faults`, `pageCount`,
`selected`, `selFirst`, `selSum` (first selected page in output order and the
sum of selected page numbers, 0 before `Ready` and for `info`), `code`
(cliargs code name for `Syntax`, else `"None"`), `reqOk`, `maxTextBytes`, and
history copies of the inputs accepted in the current process.

`safe` is the conjunction of:

- `S1_single_use`: `opens <= 1`, `loads <= 1`, `publications <= 1`.
- `S2_no_io_without_valid_command`: `opens > 0` implies the accepted `cmd`
  has a command route, `fault == "None"`, `not(help)`, `file` in
  {`ok`, `marker`, `afterTerm`}, a valid `spec` and `maxText != 2`.
- `S3_load_needs_bounded_snapshot`: `loads == 1` implies `opens == 1`, the
  accepted snapshot was `Ok` with `1 <= bytes <= 67 108 864` and a header.
- `S4_result_needs_every_check`: `stdout == "Result"` implies `loads == 1`,
  load status `Ok`, `1 <= pageCount <= 100 000`, the selection resolved
  inside `1 ..= pageCount` with `selected <= 10 000`, and an accepted
  `rendered("Ok")`.
- `S5_encrypted_never_publishes`: an accepted `loaded("Encrypted", _)`
  implies `stop == "Encrypted"` and `stdout == "None"` from then on.
- `S6_publication`: `publications == 1` implies `phase == "Done"` and
  `stdout != "None"`; `phase == "Done"` with `stdout == "None"` implies
  `publications == 0`.
- `S7_exit_zero`: at `Done`, `exitCode == 0` iff `stop` is `Help` or
  `Completed`; `Completed` implies `stdout == "Result"` and
  `publications == 1`.
- `S8_exit_table`: at `Done`, `exitCode` equals the model's own table of
  section 11; before `Done` it is -1.
- `S9_usage_and_help_never_open`: `stop` among the usage stops, or `Help`,
  implies `opens == 0` and `loads == 0`.
- `S10_selection_sound`: after `Ready` for `pages` and `text`,
  `1 <= selected <= min(pageCount, 10 000)`, `1 <= selFirst <= pageCount`;
  for `info`, `selected == 0`.
- `S11_no_duplicates`: an accepted `cmd` with two intersecting `spec` items
  never has `opens > 0`.

Named runs, each deterministic and ending in a check of the final state:
`success_run` (`info` on a valid file; final `phase == "Done"`,
`exitCode == 0`, `stdout == "Result"`, `opens == 1`, `loads == 1`, numeric
`publications == 1`), `pages_success_run`, `text_success_run`,
`selection_order_run` (`3,1`), `open_range_run` (`2-`), `help_run`,
`help_in_command_run`, `command_required_run`, `unknown_command_run`,
`write_option_run` (`--output`), `remote_rejected_run`,
`duplicate_option_run`, `pages_on_info_run`, `missing_file_run`,
`two_files_run`, `url_file_run`, `stdin_file_run`, `file_after_terminator_run`,
`bad_pages_run`, `overlap_pages_run`, `open_overlap_run` (`5-,7`),
`descending_pages_run`, `bad_max_text_run`, `open_failed_run`,
`not_regular_run`, `empty_run`, `too_large_run`, `changed_run`,
`no_header_run`, `invalid_pdf_run`, `encrypted_run`, `zero_pages_run`,
`too_many_pages_run`, `out_of_range_run`, `selection_too_large_run`
(10 001 pages, no `--pages`), `geometry_invalid_run`, `native_failed_run`,
`no_memory_run`, `output_failed_run`, `help_output_failed_run`,
`out_of_order_run`, `marker_path_run`.

Out of model scope: rendering, escaping, text transcoding, geometry
arithmetic, real file and native behaviour, argument numbers. Package tests
and `tests/check.py` cover them.

## 15. Replay (`odin/pdfcli/replay`)

Imports `q "../../../vendor/raven/quint-odin"`, `pdfcli ".."` and
`cliargs "../../cliargs"`. It never opens a PDF and calls no host procedure.

- Trace text is untrusted. Every name decodes to an enum or a table index;
  every integer is range-checked (`lo`, `hi` in 0 ..= 999 999, at most 33 spec
  items, counters non-negative, `exitCode >= -1`). A failure is `DECODE` with
  a fixed message. No ITF string is printed, stored or passed to production
  code.
- Inputs are decoded before and independently of the expected state.
- `decide`: the replay builds a real argv from the decoded facts out of its
  own static strings (`info`, `pages`, `text`, `merge`, `--pages`,
  `--max-text-bytes`, `--output`, `--remote=prod`, the file names
  `/tmp/a.pdf`, `-`, `https://example.invalid/a.pdf`, a 1024-byte name and
  `/tmp/SYNTHETIC-CLI-MARKER.pdf`) and renders the spec list into a local
  512-byte buffer from the decoded integers and `specForm`. It then calls
  `pdfcli.decide` and `pdfcli.machine_decide`.
- `snapshot`, `loaded`, `rendered`, `written`: the matching machine procedure
  with the decoded enum and numbers. `init`, `reset`: `machine_init`.
- `compare` reads actual values only from the `Machine`, the last `Decision`
  and production procedures (`machine_exit`, `exit_code`, `selected_page`),
  and calls `q.check_field` once per observable with exactly these names:
  `phase`, `stop`, `exitCode`, `stdout`, `command`, `opens`, `loads`,
  `publications`, `faults`, `pageCount`, `selected`, `selFirst`, `selSum`,
  `code`, `reqOk`, `maxTextBytes`, `file_equal`. `selSum` is computed by
  iterating `selected_page` over the production `Resolved`; `file_equal`
  compares `Request.path` with the replay's own static string. No expected
  field is written into the state or used to choose an actual value.

Required behaviour: a `success_run` trace whose final `publications` was
changed from 1 to 0 makes the replay exit 1 and print `STATE_MISMATCH` and
`field publications: expected`. `tests/invalid/marker.itf.json` (an unknown
enum name containing `SYNTHETIC-CLI-MARKER`) fails with `DECODE` and the
marker never appears in the output. The runner replays exactly the files named
on its command line.

## 16. Proof obligations for the design review (`proofs/Pdfcli.lean`)

The design review wrote and owns the Lean (R8). Proved theorems, all in
namespace `Pdfcli`, with no `sorry`, admit or added axiom:

| Obligation | Theorems |
| --- | --- |
| P1 exit table | `P1_exit_zero_iff`, `P1_exit_range` (every code is 0 to 7), `P1_usage_exit_two`, `P1_encrypted_six` |
| P2 bounded readers | `P2_number_value` (result = independent positional value `dsum`, in range, at most `maxDigits` digits), `P2_number_complete` (every well-formed in-range string is accepted), `P2_intermediate_bound` (every accumulator value is below `10^maxDigits`), `P2_page_fits_u32`, `P2_text_limit_range` |
| P3 grammar | `P3_pages_ok` (1 to 512 bytes, at most 32 well-formed items in written order, pairwise disjoint), `P3_parse_selOk` (an accepted non-empty list passes the machine's `sel_ok`) |
| P4 duplicates | `P4_duplicate_iff` (`Pages_Duplicate` iff the form is valid and two items meet), `P4_meets_shares_page` (meeting means a shared page) |
| P5 resolve sound | `P5_resolve_sound`: `total` distinct pages (`Distinct`), `1 <= total <= 10 000`, each in `1 ..= n`, written order with open ends closed at `n`, `all` is `1 ..= n` |
| P6 resolve complete | `P6_resolve_complete` (out of range iff an item starts or a closed item ends beyond `n`; then too large iff total > 10 000), `P6_total_fits_u32` (total <= 32 * 100 000 < 2^32), `resolve_le` |
| P7 admission | `P7_usage_stop`, `P7_help_needs_scan`, `P7_run_admissible`, `P7_admissible_run`, `P7_run_cmd`, `P7_no_file_effects` (help, usage and a guard-refused run never open or load whatever calls follow), `P7_no_io_without_valid_command` (an opened file implies every row of section 5 passed and the guard accepted command, selection and budget) |
| P8 single use | `P8_single_use`: `opens`, `loads`, `publications` <= 1 over every call sequence; `loads = 1` implies the accepted snapshot reported `Ok`, `1 <= bytes <= 64 MiB` and a header |
| P9 publication | `P9_publication` (stdout `Result` implies snapshot `Ok` bounded with header, load `Ok` with `1 <= page_count <= 100 000`, render `Ok`, one open, one load), `P9_encrypted` (encrypted never publishes, exit 6), `P9_exit_zero` (exit 0 implies one publication whose write succeeded) |
| P10 refusals | `P10_refusal_frame` (a wrong-phase call equals `refuse`, which changes only `faults`), `P10_faults_bounded`; `reachable_inv` (the invariant `Inv`, the machine part of `safe`, holds in every reachable state) |
| P11 effect shell | `P11_shell_shape` (effects are, in order: snapshot, load, free snapshot, pages, close, then at most one stdout write and one stderr report), `P11_no_file_effects`, `P11_cleanup` (close iff `load` returned `Ok`; free iff `snapshot` returned `Ok`; each effect at most once) |
| P12 text budget | `takeU_le`, `takeU_cut`, `takeU_prefix` (the `room + 2` copy gives the same bytes and cut as the whole string), `P12_withheld_cut`, `P12_text_budget` (`textBytes <= max_text_bytes`, no underflow), `P12_truncated_last`, `P12_pages_bound` |

The machine theorems use proof-only history fields (`snapSt`, `snapBytes`,
`snapHeader`, `loadSt`, `rendSt`, `wroteOk`) that record the inputs of the
accepted calls; the Odin `Machine` need not store them (the Quint model keeps
the same history copies). `takeU` models `take_utf8` on UTF-8 lengths only.

Not proved in Lean, owned by package tests (section 18.1) instead: UTF-8
validity of `take_utf8` output, JSON escaping (former P12: escapes, no raw
control byte, round trip by a JSON parser, at most 6 times growth), `milli`
rendering (former P13) and `page_geometry` (former P14). They are total
functions over small or exhaustively enumerable inputs and are tested at every
boundary named in 18.1.

Original obligation text, kept as the reference for those tests:

- `P2_number`: the page-number reader accepts exactly the strings of 1 to 6
  ASCII digits without a leading zero whose value is in 1 ..= 100 000, and
  returns that value computed by an independent digit-sum definition; every
  intermediate value is below 10^6. Same shape for `parse_text_limit` with 8
  digits and 1 ..= 16 777 216.
- `P3_pages_grammar`: `parse_pages s` succeeds iff `s` is in the grammar of
  section 6 (against an independent specification: split on commas, then on
  at most one dash) with every item ordered, at most 32 items and at most 512
  bytes; the result lists the items in order.
- `P4_pages_disjoint`: `parse_pages` succeeds only when the items are
  pairwise disjoint with open ends read as 100 000; it returns
  `Pages_Duplicate` iff the form is valid and two items intersect.
- `P5_resolve_sound`: if `resolve sel n = (r, None)` with
  `1 <= n <= 100 000`, then the page list enumerated by `selected_page` has
  length `r.total`, `1 <= r.total <= 10 000`, every page is in `1 ..= n`, the
  list has no duplicate, and it equals the concatenation of the written items
  in order with open ends replaced by `n`. For `all` it is `1 ..= n`.
- `P6_resolve_complete`: `resolve` returns `Page_Out_Of_Range` iff some item
  starts or ends beyond `n`, and otherwise `Selection_Too_Large` iff the
  total exceeds 10 000. No arithmetic in it exceeds 100 000 * 32.
- `P7_admission`: over the facts of section 5, `decide` yields `Run` iff rows
  1 to 12 all pass and help was not requested; help wins only after an
  error-free scan; a `Run` request has a non-empty path of at most 1023 bytes
  without NUL, not `-`, without a URL prefix. Composed with the machine over
  every call sequence: `opens > 0` implies such a `Run` decision
  (`no_io_without_valid_command`).
- `P8_single_use`: over every call sequence `opens <= 1`, `loads <= 1`,
  `publications <= 1`; `loads = 1` implies an accepted snapshot `Ok` with a
  header and `1 <= bytes <= MAX_INPUT_BYTES`.
- `P9_publication`: `stdout = Result` implies accepted `snapshot Ok`,
  `loaded Ok` with `1 <= page_count <= 100 000`, a successful `resolve` (or
  `info`) and `rendered Ok`; an accepted `loaded Encrypted` or `Invalid`
  never leads to `stdout = Result`; exit 0 implies `publications = 1` and the
  write succeeded.
- `P10_refusal_frame`: a refused call leaves every field except `faults`
  unchanged; `faults` saturates at 255; the machine part of `safe` holds in
  every reachable state.
- `P11_take_utf8`: for every unit list and `room`, the output is valid UTF-8,
  its length is at most `room`, it is the encoding of the longest prefix of
  whole scalars that fits (lone surrogates read as U+FFFD), and `cut` is true
  iff a scalar was left over. If the caller supplied the first
  `min(len, room + 2)` units of a longer string, the output equals the output
  for the whole string and `cut` is true whenever units were withheld.
- `P12_escape`: for valid UTF-8 input the escaped output is valid UTF-8,
  contains no byte below 0x20, no 0x7F, and no `"` or `\` outside an escape
  pair; decoding it by the JSON string rules returns the input (so escaping
  is injective); its length is at most 6 times the input length.
- `P13_milli`: for `1 <= m <= 10^9` the rendered number has no exponent, no
  leading zero other than a single `0` before the dot, at most three
  fraction digits, no trailing fraction zero, and its rational value times
  1000 equals `m`.
- `P14_geometry`: rotation normalization returns a value in
  {0, 90, 180, 270} iff the angle is a multiple of 90, for every `i32`
  including the minimum; the effective box is inside the media box.

Assumptions, not proved: `cliargs.parse` behaves as its own contract
(`odin/cliargs/proofs/Cliargs.lean`), in particular `scan = help` only after
an error-free scan; `decide` maps argv to the `Facts` of the Lean gate
(rows checked in the Lean order, which differs from section 5 only between
rows whose routes are disjoint); the Odin `parse_pages` scanner agrees with
the split-based Lean reference; the shell calls the host and the machine as in
section 7 (modelled by `shell`); `f64` rounding in `page_geometry`; all file
and native behaviour.
The link from the Lean models to Odin is the replay and the package tests,
which include a differential test of `parse_pages` and `resolve` against a
slow reference over every spec of length up to 7 on the alphabet
`1`, `2`, `0`, `-`, `,`.

## 17. Assumptions read from reference code, not executed here

| # | Assumption | Source | If false |
| --- | --- | --- | --- |
| A1 | The CoreFoundation, CoreGraphics and PDFKit calls of 7.2 other than `CGPDFDocumentGetVersion` work from Odin as bound in bukko `native.odin`, `source.odin`, `text.odin` | bukko reference | none known; these paths are tested there |
| A2 | `CGPDFDocumentGetVersion(doc, &major, &minor)` with two C `int` is public and reports the header version | Apple headers, not in bukko | the implementer reports it; the contract field `version` cannot be met another way without a review |
| A3 | `CGPDFDocumentCreateWithProvider` returns a document for an encrypted file and `CGPDFDocumentIsEncrypted` is true for it | bukko `open_bytes` locked path and `fixture.swift` | as A2 |
| A4 | `PDFPage string` is nil or empty for a page without text | bukko `page_text` | both are handled as empty text |
| A5 | PDFKit extracts the text of a hand-assembled PDF that uses a non-embedded Type0 font with a `ToUnicode` CMap | not verified | test fixtures switch to builder F2 (section 18.2); no contract change |
| A6 | `open` with `O_NONBLOCK` returns at once on a FIFO without a writer, and `O_NOFOLLOW` gives `ELOOP` on a symlink leaf | POSIX and macOS `open(2)` | as A2 |

Checked against repository code: `cliargs.parse` reserves `help`, `-h`,
`remote`, `all-remotes`, returns help only after an error-free scan, leaves
`rest` untouched, classifies a lone `-` and an empty string as positional and
never allocates. `aicli.decide`, `aicli.RUN_ITEMS` and `aicli.process_main`
are public. `vendor/raven/quint-odin` provides `Driver`, `run_cli`,
`check_field`, `DECODE` and `STATE_MISMATCH`.

## 18. Tests

All tests are local and offline: no network, provider, credential, real-world
sample or package install. Fixtures are synthetic and generated at test time
under `.raven/noko-pdfcli/`.

### 18.1 Package tests (`odin test odin/pdfcli`, debug and speed)

- `decide`: every row of section 5 with its exact stop, and the argument
  number for each cliargs code; help at each level; FILE through `--`;
  `--pages` on `info`; `--output`, `--password-file`, `--repair`, `--force`,
  `--in-place`, `--remote`, `--all-remotes`.
- `parse_pages`, `resolve`: boundaries `1`, `100000`, `100001`, `0`, `01`,
  7 digits, 32 and 33 items, 512 and 513 bytes, `3,1`, `2-`, `5-,7`, `5-,3`,
  `1-3,3`, descending, every malformed separator; totals 10 000 and 10 001;
  the differential test named in section 16.
- `take_utf8`: ASCII, Japanese, a surrogate pair, lone high and low
  surrogates, U+0000, `room` 0 to 5 around each scalar width, the
  `room + 2` prefix property.
- JSON: every escape row of 8.3; golden lines for `info`, `pages` and `text`
  equal to section 8; `milli` cases `1`, `999`, `1000`, `160000`, `595276`,
  `841890`, `1000000000`.
- `page_geometry`: crop inside media, crop outside media, unusable crop,
  unusable media, angles -90, 0, 90, 270, 360, 450, 45, `min(i32)`, NaN and
  infinite sizes, the dimension bounds.
- Machine: every row of section 13, every refusal, a forged `Usage` decision
  carrying `Help` or `Completed`, forged `Run` decisions (R4: `info` with a
  selection, zero items, 33 items, `first = 0`, `first > last`, an overlap,
  `max_text_bytes` 0 and 16 777 217) each giving `Internal`, counters after
  each path, and `machine_written` reaching `Done` from every usage stop (R3).
- Argument numbers (R1, R2): `pdf info --bogus` is argument 3, `pdf --bogus`
  argument 2, `pdf info a b` is `Unexpected_Positional` at argument 4,
  `pdf info a -- b` is `File_Arity`.
- Cleanup (R5): a snapshot `Ok` without a header frees the buffer with no
  `load` call; a `load` returning `Invalid`, `Encrypted` or `No_Memory` gets no
  `close`; `load` `Ok` followed by `Page_Out_Of_Range`, `Too_Many_Pages`, a
  zero count or a render failure gets exactly one `close`.
- `execute` with a scripted `Host` and a tracking allocator: zero host calls
  other than `write` for help and every usage stop; exactly one `snapshot`
  and at most one `load`; `close` called exactly once whenever `load`
  returned a document; snapshot freed before the first `geometry` or `text`
  call; no `write(.Out)` before `rendered`; each status of rows 13 to 31 with
  its exit code; truncation across pages with later pages omitted; allocation
  failure at each allocation site; stdout write failure; no rendered stderr
  line contains a byte of any argument or of the scripted page text.
- Native (Darwin): PDFs assembled in the test from byte literals with
  computed offsets and passed to `load` directly: page count, version,
  geometry with a crop box and `/Rotate 90`, blank page text, release on
  every failure path with the tracking allocator, garbage bytes with a valid
  header give `Invalid`.
- Surface: a test loads this package's own sources at compile time and
  asserts that the foreign function names and Objective-C selectors are
  exactly the list of section 7.2 and that no pure file has a foreign import.

### 18.2 `tests/check.py ABSOLUTE_PATH_TO_NOKO`

Standard library only. Exits nonzero unless given exactly one absolute path to
an executable. Work directory `.raven/noko-pdfcli/check-XXXXXX/` whose name
contains `SYNTHETIC-PDF-MARKER`. The parent environment carries canaries
(`NOKO_PLUGIN_ID`, `NOKO_PDF_PASSWORD`, an API-key name, `HOME` pointing to a
missing directory). Every run has a timeout and stdin held open on a pipe; a
run that waits is killed and reported.

Fixture builder F1 writes uncompressed PDFs from Python bytes with computed
cross-reference offsets:

- `doc.pdf`, version 1.7, four pages with media box 220 x 160 and crop box
  `[20 30 180 130]`: page 1 Latin text `Noko 2026`, a quoted token with `"`
  and `\`, and Japanese `日本語` (Type0 font, `Identity-H`, `ToUnicode`
  CMap); page 2 blank with `/Rotate 90`; page 3 text with `/Rotate 180`;
  page 4 text with `/Rotate 270` whose content includes
  `SYNTHETIC-PDF-MARKER`.
- `locked.pdf`: standard security handler V1 R2 with a non-empty user
  password, and `open.pdf`: the same with an empty user password. RC4 and the
  key derivation are written in the test with `hashlib.md5`.
- `v14.pdf` (header `%PDF-1.4`), `garbage.pdf` (valid header, random-looking
  constant bytes), `noheader.bin`, `empty.pdf` (0 bytes), `big.pdf` (sparse,
  67 108 865 bytes), `edge.pdf` (sparse, exactly 67 108 864 zero bytes).

If A5 fails on the gate host, the Japanese page comes from builder F2: the
same script calls CoreGraphics and CoreText through `ctypes` (system
frameworks only) to draw the page with an embedded subset font, as bukko
`fixture.swift` does. Assertions do not change.

Cases, each asserting exit code, exact stdout bytes or parsed JSON, and a
stderr that matches
`\A(noko: (usage|error): [^\n]+\n|noko: try 'noko pdf --help'\n)*\Z`, is
empty on exit 0 and contains neither the marker nor any path component:

- Help: `pdf --help`, `pdf -h`, `pdf info --help`, `pdf text --help` give one
  identical text starting with `noko pdf:`, exit 0. `noko --help`, `-h`,
  `ai --help` and `ai run --help` are identical to each other, start with
  `noko ai run:` and end with the discovery suffix. `noko --version` has no
  suffix. `noko` with no argument is still exit 2 `unknown command`.
- `info`: exact line `{"schema":"noko.pdf.info/1","pageCount":4,"version":"1.7"}`;
  `v14.pdf` reports `1.4`.
- `pages`: exact line for all pages (160 x 100 at 0 and 180, 100 x 160 at 90
  and 270); `--pages 3,1`, `--pages 2-`, `--pages=4`; key order checked with
  `object_pairs_hook`.
- `text`: stdout is UTF-8, one LF at the end and none elsewhere, parses as
  JSON; page 1 text contains `Noko 2026`, `日本語` and the quoted token, and
  the raw stdout contains the UTF-8 bytes of `日本語` and no `日`; page 2
  is `"bytes":0,"truncated":false,"text":""`; pages 3 and 4 contain their
  tokens; `bytes` equals the UTF-8 length of each `text`, `textBytes` their
  sum; the marker appears only inside page 4's `text`.
- Truncation: `--max-text-bytes 4` and `1`: every `text` is valid UTF-8 within
  the budget, the cut page has `truncated` true, later pages are absent, the
  top level is `truncated` true; `--max-text-bytes 16777216` accepted,
  `16777217`, `0`, `01`, `1k` rejected.
- Selection errors before I/O (run against a missing file to show nothing was
  opened: exit 2, not 7): `0`, `01`, `1,,2`, `1-2-3`, ` 1`, `3-1`, `1000000`,
  `100001`, 33 items, `2,2`, `1-3,3`, `5-,7`. After load: `--pages 5` and
  `--pages 4-9` exit 2 with `beyond the last page`.
- Refusals from argv, exit 2, with a missing file where one is named:
  `pdf`, `pdf merge a b`, `pdf info`, `pdf info a b`, `pdf info ""`,
  `pdf info -`, `pdf info https://example.invalid/a.pdf`,
  `pdf info file:///tmp/a.pdf`, a 1024-byte name, `--output`, `--output-dir`,
  `--in-place`, `--force`, `--password-file`, `--password-stdin`, `--repair`,
  `--remote=prod`, `--all-remotes`, `--pretty`, `--version`,
  `info --pages 1`, `--pages -1`, duplicate `--pages`.
- File refusals: missing file, mode-000 file and a Unix socket (which
  `open` refuses) exit 7; directory, FIFO with no writer (must return within
  5 s), `/dev/null`, symlink to `doc.pdf` exit 3; a symlinked parent directory is accepted; `-- -odd.pdf`
  is read; `empty.pdf` exit 4; `big.pdf` exit 5; `edge.pdf`, `noheader.bin`
  and `garbage.pdf` exit 4; `locked.pdf` and `open.pdf` exit 6 for all three
  commands with empty stdout.
- Read-only: the fixture directory is mode 555 during the runs and its
  listing (names, sizes, modification times) is unchanged afterwards; no file
  appears in the working directory.
- Closed stdout for `pdf --help` and `pdf info doc.pdf`: exit 1, no signal
  death. A full run of the script completes within its own time budget in
  both debug and speed builds.

### 18.3 Model and replay

`quint test pdfcli.qnt --match '_run$'` produces one ITF file per named run;
the replay accepts all of them, the 100 simulated traces of `safe`, and every
`tests/*.itf.json`. A failing trace is shrunk with `raven-quint shrink`, kept
under `tests/` and replayed before and after the fix.

## 19. Coordinator-owned integration (not changed by this package)

- `mise.toml`: `build:noko` builds `odin/cmd/noko` with
  `-vet -vet-packages:main,aicli,pdfcli`; a new `test:pdfcli`; the `deps.py`
  rules of section 2.
- `scripts/verify-design.sh`, `scripts/check-noko.sh`,
  `scripts/test-design-gate.sh`: accept `pdfcli` / `Pdfcli`.
- `scripts/check-replay-mutation.py`: entry
  `"odin/pdfcli": ("success_run", "publications")`, mutating 1 to 0, plus the
  `tests/invalid/marker.itf.json` `DECODE` check.
- Both `odin/pdfcli/tests/check.py` and `odin/aicli/tests/check.py` run
  against the `odin/cmd/noko` binary in debug and speed builds.

No contract change after approval: a later change to any syntax, stop, exit
code, output field, cap or observable name in this document needs a new
review.
