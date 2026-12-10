# IMPL-03B Wave 4: Anydoc Official Plugin (`crates/plugins/anydoc`, `bins/noko-anydoc`)

**Plan ID**: `p3b-12-plugin-anydoc`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-s3-anydoc.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4 `IMPL-03B-DR-01`/`DR-04`, §5.2, §7.2(4), §8 W4-D21-11); `formal/NokoSpec/Plugins/SocialWebApple/S3AnydocPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the Anydoc official plugin (`noko-plugin-anydoc-{core,native,external,cli}`) and standalone/plugin binary (`bins/noko-anydoc`), including:
1. In-repository safe pure-Rust 12-format native converter (`noko-plugin-anydoc-native`, `IMPL-03B-DR-01`) handling all 12 formats (`doc`, `docx`, `odt`, `pdf`, `ppt`, `pptx`, `rtf`, `epub`, `excel`, `ods`, `odp`, `csv`, including compressed ZIP/DEFLATE OOXML/ODF/EPUB containers via pure-Rust RFC 1951 DEFLATE/ZIP parsing) inside a panic-catching worker (`catch_unwind`).
2. Safe `rustix::fs` fd-relative `SafeRootReader` + deterministic `AnydocRaceHooks` (`IMPL-03B-DR-04`) proving strict root acquisition, intermediate/leaf symlink & FIFO nonblocking rejection, and post-stat concurrent file growth rejection with zero converter invocations.
3. Optional operator-only `NOKO_ANYDOC_BIN` exec backend (`noko-plugin-anydoc-external`) staging ONLY validated bounded bytes in a `0600` temp file inside a `0700` `noko-fsafe::Container`, plus strict workflow converter authority rejecting workflow overrides (`addon.env`, `config.binaryPath`, workflow `--anydoc-bin`).
4. Both standalone CLI subcommands (`convert`, `detect`, `formats`, `--version`, `--help`) and the exact nested `workflow-convert` (`noko/file-markdown-convert`, `riela/file-markdown-convert`) payload & `when` signals.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or `crates/foundation/noko-fsafe/`.
- Do NOT pull uncached `anydoc`, `zip`, or `flate2` crates (`IMPL-03B-DR-01`).
- Do NOT ever pass user-supplied raw paths to either native or external converter backends.

### Write Ownership

- **writePaths**: `crates/plugins/anydoc/noko-plugin.toml`, `crates/plugins/anydoc/core/src`, `crates/plugins/anydoc/core/tests`, `crates/plugins/anydoc/native/src`, `crates/plugins/anydoc/native/tests`, `crates/plugins/anydoc/external/src`, `crates/plugins/anydoc/external/tests`, `crates/plugins/anydoc/cli/src`, `crates/plugins/anydoc/cli/tests`, `bins/noko-anydoc/src`, `impl-plans/active/p3b-12-plugin-anydoc.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/foundation/noko-fsafe/src/root.rs` (safe `rustix::fs` `openat`/`stat` idioms) and `crates/core/noko-memory/src/` (pure-Rust RFC 1951 DEFLATE decompression if helpful, remembering zero cross-layer dependency — implement clean local bounded DEFLATE/ZIP reader inside `noko-plugin-anydoc-native`).

1. **`core`**:
   - Exact 12 `Format` variants (`Doc`, `Docx`, `Odt`, `Pdf`, `Ppt`, `Pptx`, `Rtf`, `Epub`, `Excel`, `Ods`, `Odp`, `Csv`), case-insensitive `format_from_extension` (`docm->docx`, `pptm/ppsx/ppsm->pptx`, `pps/pot->ppt`, `xlsx/xlsm/xlsb/xls/excel->excel`), content-sniff `detect_format(&[u8])`, `resolve_format(explicit, content, ext)` (`explicit > content > ext`).
   - Exact `ErrorKind` variants (`Unsupported`, `Malformed`, `Encrypted`, `ResourceLimit`, `MissingPart`, `Io`, `InvalidArgument`, `Panic`, `Internal`, `Unknown`, `PolicyBlocked`).
   - Limits (`max_input_bytes` default 25M / ceiling 256M; `max_markdown_bytes` default 1M / ceiling 8M with UTF-8 scalar-boundary safe `truncate_markdown`; `max_documents` default 10 / ceiling 50).
   - `Engine` trait (`fn convert(&self, input: &[u8], format: Format) -> Result<String, ErrorKind>` — takes `&[u8]` ONLY, never paths), `ConverterSelection` (`select_converter(mode, operator_bin, workflow_override)` mapping 1:1 to `S3AnydocPolicy.selectConverter`).
   - **`SafeRootReader` + `AnydocRaceHooks` (`IMPL-03B-DR-04`)**:
     - `AnydocRaceHooks` trait (default no-op): `before_root_ancestor_open(&self, component: &str)`, `before_intermediate_dir_open(&self, component: &str)`, `before_leaf_open(&self, rel_path: &str)`, `after_leaf_stat_before_read(&self, rel_path: &str, stat_size: u64)`.
     - `open_root(path, hooks)`: rejects NUL/`..`, walks every ancestor component from `/` or `.` with `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` invoking `before_root_ancestor_open` before each component open.
     - `read_bounded(rel, max_input_bytes, hooks)`: validates `rel` via `noko-fsafe::split_rel`, walks intermediate dirs with `O_DIRECTORY | O_NOFOLLOW` invoking `before_intermediate_dir_open`, invokes `before_leaf_open`, opens leaf with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, verifies `S_ISREG` and `stat_size <= max_input_bytes`, invokes `after_leaf_stat_before_read`, reads via `File::take(max_input_bytes + 1)` rejecting `bytes.len() > max_input_bytes` with `ErrorKind::ResourceLimit`.
     - Empty `allowed_roots`: workflow mode pins `workingDirectory` strictly; standalone mode pins target file's parent dir strictly.
   - `FileMarkdownRequest` workflow adapter (`version` `None | Some("1")`, deduplicated `inputs.path`/`inputs.paths`, fail closed on non-empty `addon.env`, `config.binaryPath`, or workflow `--anydoc-bin`, nested `fileMarkdown` envelope + `when: { always, has_markdown, has_failures }`).
2. **`native`**:
   - Pure safe Rust `NativeEngine` supporting all 12 formats behind `Engine`:
     - Bounded ZIP + RFC 1951 STORED/DEFLATE archive reader (with decompression bomb cap) for XML-based office/ebook containers (`docx` `word/document.xml`, `pptx` `ppt/slides/slide*.xml`, `excel` `xl/sharedStrings.xml` + `xl/worksheets/sheet*.xml`, `odt`/`ods`/`odp` `content.xml`, `epub` XHTML chapters) rejecting encrypted/corrupt archives (`Encrypted`/`Malformed`/`MissingPart`/`ResourceLimit`).
     - Safe parsers for `csv` (Markdown table), `rtf` (control-word stripping), `pdf` (text stream extraction / `%PDF-` header & `/Encrypt` detection -> `Encrypted`), and legacy binary `doc`/`ppt` text extraction.
   - Executes inside `std::panic::catch_unwind` worker mapping panics to `ErrorKind::Panic`.
3. **`external`**:
   - Operator-only `NOKO_ANYDOC_BIN` (never `PATH`) verifying `--version` matches `<v> (anydoc <v>)`, staging pre-validated `&[u8]` in `0600` temp file inside `0700` `noko-fsafe::Container`, invoking `<bin> convert <tempfile> --json [--format <format>]` via `noko-procrun` with process-group kill on cancellation, always cleaning up temp container on exit.
4. **`cli` + `bins/noko-anydoc`**:
   - Standalone subcommands (`convert`, `detect`, `formats`, `--version`, `--help`) + workflow action `workflow-convert`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Do NOT grow the test file before `fstat` in the post-stat growth test — `after_leaf_stat_before_read` MUST verify `stat_size <= max_input_bytes` first, then append bytes to trigger the streaming `take(max_input_bytes + 1)` cap! Every race test MUST assert BOTH that its synchronization hook fired AND that a spy `Engine` recorded **0** invocations.
- **Required Tests** (mapping 1:1 to `S3AnydocPolicy.lean` + `proptest`):
  - All 12 formats (including real minimal compressed ZIP/DEFLATE `.docx`, `.pptx`, `.xlsx`, `.odt`, `.ods`, `.odp`, `.epub` fixtures, plus `.csv`, `.rtf`, `.pdf`, `.doc`, `.ppt`) convert cleanly via default `NativeEngine`.
  - Extension aliases (`xlsx`, `XLSX`, `xlsm`, `xlsb`, `xls`, `docm`, `pptm`, `ppsx`, `ppsm`, `pps`, `pot`) and `resolve_format` precedence (`anydoc_extension_aliases_sound`, `anydoc_format_precedence`).
  - Deterministic OS race suite (`SafeRootReader` + `AnydocRaceHooks` + spy `Engine` asserting 0 invocations on all rejections):
    1. Normal in-root file -> succeeds, 1 converter invocation with exact bytes.
    2. `before_root_ancestor_open` swaps root ancestor to symlink -> `PolicyBlocked`, hook fired, 0 invocations.
    3. `before_intermediate_dir_open` swaps subdirectory to symlink -> `PolicyBlocked`, hook fired, 0 invocations.
    4. `before_leaf_open` swaps leaf to symlink -> `PolicyBlocked`, hook fired, 0 invocations; swaps leaf to named FIFO (`mkfifo`) -> immediate non-blocking rejection, hook fired, 0 invocations.
    5. `after_leaf_stat_before_read` verifies `stat_size <= max_input_bytes` then appends past cap -> `ResourceLimit` at stream cap, hook fired, 0 invocations.
  - Workflow mode with `config.binaryPath`, non-empty `addon.env`, or `--anydoc-bin` -> `PolicyBlocked` before open/spawn (`anydoc_workflow_converter_operator_controlled`).
  - `workflow-convert` with 2 docs (1 ok, 1 failing) + `continueOnError: true` -> exact nested `fileMarkdown` payload, counts, `when: { always: true, has_markdown: true, has_failures: true }`; UTF-8 multi-byte truncation preserves valid UTF-8 and `<= max_bytes`.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-anydoc-core -p noko-plugin-anydoc-native -p noko-plugin-anydoc-external -p noko-plugin-anydoc-cli -p noko-anydoc -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-anydoc-core -p noko-plugin-anydoc-native -p noko-plugin-anydoc-external -p noko-plugin-anydoc-cli -p noko-anydoc --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-anydoc-core -p noko-plugin-anydoc-native -p noko-plugin-anydoc-external -p noko-plugin-anydoc-cli -p noko-anydoc --locked` -> exit 0.

- [x] All 4 Anydoc library crates and `bins/noko-anydoc` implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [x] Synthetic fixtures exercise all 12 native format enums; all 5 deterministic OS race tests (asserting hook firing + zero converter invocations), workflow converter-authority tests, and Lean-invariant tests pass under `--locked`; Progress Log updated. Full format fidelity remains scoped by the open criterion below.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 (implementation)
- Implemented initial core format aliases, format precedence, limits, UTF-8 truncation, byte-only engine interface, and converter selection policy with focused unit tests.
- Remaining: content detection, safe root reader and race suite, native and external converters, CLI/workflow wiring, 12-format fixtures, and full acceptance verification. The suggested `noko-memory` DEFLATE reference contains no decoder; a local bounded implementation remains necessary.

### Session: 2026-11-29 (continuation 1)
- Added fd-relative reader with race hooks and tests, an operator-exec backend, initial native ZIP/DEFLATE and format extractors, and workflow validation and envelope helpers.
- Acceptance remains open: standalone and workflow execution are not wired; real-format conversion fidelity, particularly OLE, PDF streams and spreadsheet shared strings, remains incomplete. Native fixtures and execution bounds require further work. External failure/cancellation cleanup requires tests.

### Session: 2026-12-03 (P11-FIX-BIN-ANYDOC)
- Wired the standalone binary to CLI dispatch for conversion, detection, format listing and workflow conversion, using bounded root-relative reads and the native or operator-selected external engine. Added the fixed workflow action argument to the plugin manifest.
- Added binary fixture coverage for help, formats, invalid arguments, CSV conversion and detection, and workflow conversion with a rejected converter override. This plugin has no credential or tier contract.
- Locked offline binary and CLI nextest, strict Clippy, package formatting, architecture tests and Hakari verification passed; release build and smoke evidence are recorded under `target/IMPL-07/evidence/P11-FIX-BIN-ANYDOC/`. The broader pre-existing native-format fidelity and acceptance items above remain open.

### Session: 2026-12-03 (P11-FIX-ANYDOC-COMPLETE)
- Routed runtime converter selection through the core policy and added binary coverage for the plugin-mode gate, root containment, and a test-owned operator converter.
- Verified the existing deterministic reader race tests assert hook execution and zero engine invocations on rejection. Added external converter cleanup coverage for failures and cancellation.
- Added synthetic compressed PDF and spreadsheet fixtures, bounded PDF Flate stream extraction, and worksheet shared-string index resolution.
- Added structured synthetic archive fixtures and bounded OLE parsing with DOC piece-table and PPT text-atom fixtures. Native fidelity acceptance remains open: broader OLE encodings and layouts, PDF text handling, spreadsheet XML variants, and complete representative packaging need further work; these fixtures do not establish full fidelity.
- [x] Deterministic reader race suite covers hook firing and zero engine calls for each rejection.
- [x] External cleanup tests cover process failure, invalid output, cancellation, and dropping a pending conversion.
- [ ] Native-format fidelity acceptance for all 12 formats: BIFF8 `.xls` compound workbooks return `Unsupported`; PDF hexadecimal text strings and ToUnicode CMaps are not decoded; other PDF filters and spreadsheet/OLE layout variants remain outside the exercised fixture coverage.

### Session: 2026-12-03 (P11-FIX-ANYDOC-COMPLETE review repair)
- Repaired PDF nested stream dictionaries, unsupported-filter stream handling, and `TJ` literal concatenation; added a synthetic image and compressed-text fixture.
- RTF now skips destination groups and decodes Windows-1252 hex and Unicode escapes; added a synthetic font/color table fixture. Compound BIFF8 `.xls` is explicitly rejected as `Unsupported`, with a regression fixture. DOC compressed pieces now decode Windows-1252.
- Tightened external cleanup and symlink error assertions and removed an unreachable CLI guard. Native fidelity remains open for the named limitations above.
- Verification: `target/IMPL-07/evidence/P11-FIX-ANYDOC-COMPLETE/repair-verified-anydoc-nextest.log`, `repair-verified-clippy.log`, `repair-verified-fmt-check.log`, and `repair-verified-archtest-nextest.log` (all in the same evidence directory; each `EXIT_STATUS=0`). The fixture criterion covers the explicitly supported cases and does not assert full native fidelity.

### Session: 2026-12-03 (P11-FIX-ANYDOC-COMPLETE second review repair)
- Fixed styled empty spreadsheet cells, formula cached values and inline strings; restricted row parsing to sheet data and sorted numbered worksheet parts numerically. Added a synthetic workbook regression fixture.
- Skipped identified PDF font, image, cross-reference, object and metadata streams; added a synthetic compressed binary resource fixture alongside text content.
- Decoded decimal and hexadecimal XML character references in a single pass, with invalid scalar rejection and exact paragraph tag matching; added a synthetic EPUB fixture. Cleared pending RTF surrogates on group exit.
- Native fidelity remains open for the concrete limitations listed above. Verification evidence is recorded under `target/IMPL-07/evidence/P11-FIX-ANYDOC-COMPLETE/review2-*.log`.
