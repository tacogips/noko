# PDF Plugin Design

This specification defines tier-isolated PDF inspection and manipulation as standalone tools and workflow actions.

## Overview

Owner decision D-P11-PDF selects the existing pinned lopdf 0.47.0 workspace dependency. D12, D14 and D20 govern the dual-mode plugin; D15 governs parity. D-P11-PDF-RATIFY settles worker isolation, plugin containment, cryptography, release documentation and parity inventory. Add no third-party crates and make no external network calls. Library code never reads `std::env`; only binary `main.rs` captures arguments, cwd, current executable, stdin and presence of `NOKO_PLUGIN_ID`. Keep Rust files below 1,000 lines.

## Technical Details

### Crate and tier boundaries

- `crates/plugins/pdf/core` (`noko-plugin-pdf-core`): untiered error kinds, limits, page selection, name sanitizer, tier and output policies, guarded loader and synthetic fixture builders.
- `crates/plugins/pdf/read` (`noko-plugin-pdf-read`): tier 0, pure read operations on a loaded document, without filesystem access.
- `crates/plugins/pdf/write` (`noko-plugin-pdf-write`): tier 1 mutations returning bytes, dependent on core only, never read-tier-only state.
- `crates/plugins/pdf/cli` (`noko-plugin-pdf-cli`): shared parser, envelopes, `noko-fsafe` IO, workflow parsing and supervisor; dispatches writes through a `WriteOps` trait object and does not depend on the write crate.
- `crates/plugins/pdf/cli-reader` (`noko-plugin-pdf-cli-reader`): `Role::Reader` dispatch. `crates/plugins/pdf/cli-full` (`noko-plugin-pdf-cli-full`): `Role::Full` dispatch and `WriteOps` implementation using the write crate.
- `bins/noko-pdf-reader` and `bins/noko-pdf` supply the respective entry points. The `tier_forbids` rule in `packaging/homebrew/units.toml`, checked by `noko-archtest`, ensures the reader never links the write or cli-full crate. Reader write commands return `tierDenied`.

### Commands

Both binaries provide the following reads. Page selectors `SEL` identify pages and ranges; validate selectors against the loaded document and limits before use.

| Command | Result |
| --- | --- |
| `info` | Page count, PDF version, encrypted flag, Info fields including Producer and Creator, and XMP metadata stream as a limits-capped UTF-8 string when present. |
| `outline` | Bookmark tree from `get_toc`, with title, level and page. |
| `text [--pages SEL]` | Per-page JSON `{page,text,truncated,error?}`, using `extract_text_chunks_with_limit`. |
| `pages` | Per-page width, height, MediaBox, CropBox and Rotate, resolving inherited attributes. |
| `attachments` | EmbeddedFiles name tree and FileAttachment annotations: name, sanitizedName, size, subtype and filters. |
| `images` | Per-page object id, width, height, bitsPerComponent, colorSpace, filters and encoded byte size. |
| `extract-attachments --output-dir DIR` | Extract bounded attachments with sanitized names. |
| `extract-images --output-dir DIR [--pages SEL]` | DCTDecode as `.jpg`, JPXDecode as `.jp2`; otherwise decoded bytes as `.bin` with a JSON sidecar listing filters and dimensions. |
| `validate` | Structural report of header/version, xref and trailer presence, Root/Pages reachability, page-tree cycles, declared versus actual /Count, dangling references, stream Length mismatches, undecodable streams and encryption; every finding has severity and code. |

Only `noko-pdf` supplies mutations:

- `merge IN... --output F`; `split --output-dir DIR (--ranges SEL;SEL | --each-page)`; `extract-pages --pages SEL --output F`; `delete-pages --pages SEL`; `reorder --order SEL` requires a permutation of all pages.
- `rotate --pages SEL --degrees 90|180|270|-90` adds rotation cumulatively and normalizes modulo 360.
- `set-metadata --title/--author/--subject/--keywords/--creator/--producer` sets supplied fields; `--clear-metadata` removes the Info dictionary and XMP Metadata stream.
- `optimize` calls `prune_objects`, `delete_zero_length_streams`, `renumber_objects`, and `compress`, reporting bytes before and after.
- `decrypt --password-file F|--password-stdin --output F`; `encrypt --algorithm aes-256|aes-128|rc4-128 --user-password-file F [--owner-password-file F] [--allow-legacy-rc4] --output F`. AES-256 is default, V5 R6 AESV3, with file key from existing `ring::rand::SystemRandom`; AES-128 is V4 AESV2; RC4-128 is V2 with 128-bit key and requires explicit legacy opt-in. V1 40-bit and R5 are unsupported. An encrypted input must first be decrypted or produces `passwordRequired`. Passwords never appear in output, errors or logs.

Every mutation requires `--output F`, or `--output-dir` for split, unless `--in-place` is given. In-place is limited to single-input mutations, denied in plugin mode and uses a sibling temporary file and atomic rename. Existing output requires `--force`. The output path must differ from every input path after canonicalization even with `--force`; only `--in-place` may target the input, through its sibling temporary file and atomic rename; resolve a nonexistent output through its canonical parent and validated leaf. Parent performs all writes atomically under the explicit output path or directory, with mode `0o644` via `noko-fsafe::Root::write_atomic`.

### Limits and isolation

| Limit | Default | Hard cap |
| --- | --- | --- |
| maxInputBytes | 128 MiB | 1 GiB |
| maxObjects | 500000 | 5000000 |
| maxPages | 10000 | 100000 |
| maxStreamBytes (per decompressed stream) | 64 MiB | 1 GiB |
| maxTotalDecompressedBytes | 512 MiB | 4 GiB |
| maxOutputBytes | 512 MiB | 4 GiB |
| maxTextBytes | 16 MiB | 16 MiB |
| maxExtractedFiles | 1000 | 1000 |
| maxMergeInputs | 64 | 64 |
| timeoutMs | 30000 | 600000 |

The absolute worker-request ceiling is 11,454,294,784 bytes: base64 encoding of 64 inputs of 128 MiB each plus 1 MiB for request overhead. Configured limits can impose a lower request ceiling.

For maxTextBytes, maxExtractedFiles and maxMergeInputs the default is also the cap; these limits may be lowered but not raised. Zero and values above the hard cap are usage errors. Accumulate decompressed bytes across extraction and bound all outputs. `Root::read_file` enforces the input byte limit before parsing; check `%PDF-`. Load with lopdf `strict=false`, using `force_reconstruct` only for explicit `--repair`. Pass maxStreamBytes to `LoadOptions.max_decompressed_size` and every `decompressed_content_with_limit` call. Check object count after load. Before any `get_pages`, walk the page tree iteratively with a visited set and depth limit 64; reject cycles, declared /Count above maxPages, and actual pages above the limit early.

Run operations on a worker thread with a 64 MiB stack, `catch_unwind`, and `recv_timeout`. Release uses panic=abort, and stack overflow aborts in all profiles; therefore release binaries also supervise a self-reexecuted child. Main passes `current_exe`; hidden `__pdf-worker` receives JSON on stdin containing input bytes as base64 or file descriptors, and returns results on stdout. Clear the child environment, kill it at timeoutMs, and map a signal or abort to `libraryPanic`. The worker never writes files; the parent alone performs bounded atomic writes. A source-scan test prohibits network APIs in PDF crate sources.

For attachments, lossy-decode to UTF-8, take the segment after the last slash or backslash, drop U+0000-U+001F, U+007F and colon, trim leading and trailing dots and spaces, and truncate to 120 characters. Replace empty, `.` or `..` with `attachment-<index>.bin`. Resolve collisions with `-<n>` before the extension and require `noko_fsafe::valid_component`. Image names are `p<page>-o<obj>.<ext>`.

### Envelopes and workflow policy

Success is `{status:ok, tool:noko-pdf|noko-pdf-reader, operation, result}`; errors are `{status:error, error:{kind, message, exitCode}}`. Exit codes: success 0; `usage` 2; `policyDenied`, `tierDenied`, `outputExists`, `pathEscape` 3; `invalidPdf`, `unsupported` 4; `limitExceeded`, `timeout` 5; `passwordRequired`, `wrongPassword` 6; `io` 7; `libraryPanic`, `workerFailed`, `internal` 8.

The read action runs `noko-pdf-reader` with `workflow-read`, workflow id `noko/pdf-read`; write runs `noko-pdf` with `workflow-write`, id `noko/pdf-write`. Stdin JSON is `{version:'1', addon:{config:{limits: <camelCase limits>}, inputs:{operation, path|paths, pages, outputDir|output, password?, ...}}}`. Reject with `policyDenied` any version other than 1, nonempty `addon.env`, config/inputs/variables keys naming binary or workflow overrides including `binaryPath`, `workerPath` and `NOKO_PLUGIN_ID`, a write through workflow-read, and `inPlace`. Success mirrors anydoc's workflow envelope: `{status:ok, addon, stepId, pdf:{operation, result}, replyText, when:{always:true, has_text, has_outputs, has_failures}}`.

When `NOKO_PLUGIN_ID` is present, all input and output paths must be relative, contain no `..`, and resolve through `noko-fsafe::Root` opened at cwd; symlink escape is `pathEscape`. In-place is denied. Standalone subcommands remain usable with this containment rather than anydoc's blanket block; this was requested for ratification and ratified by D-P11-PDF-RATIFY.

### Release, formal model and parity

Release unit `noko-pdf` contains binaries `noko-pdf` and `noko-pdf-reader` for four targets, with description `Tier-isolated PDF inspection and manipulation CLI and plugin tools`. Command documentation belongs in `design-docs/specs/command.md` section 5. Update release and audit count guards to 25 units and 61 binaries. The Lean policy model is `NokoSpec.Plugins.SocialWebApple.PdfPolicy`. Riela 0.3.13 has no PDF capability: record `noko-contract` parity under upstream-absent DIFF-0069, directly in the plugin inventory as ratified.

### Testing strategy

Generate test PDFs in-test with lopdf. Cover normal read, mutation, selection, output, workflow and tier behavior, plus truncated xref, recursive object references and Pages cycles, a Flate decompression bomb exceeding maxStreamBytes, declared /Count 2^31 and a real tree exceeding a lowered maxPages, stack-overflow-depth nesting, wrong passwords and traversal attachment names. Exercise process timeout, abort and cleanup, path and symlink containment, atomic writes, output collisions, all limits and password secrecy. Verify offline, with source scan and dependency tier checks, formal properties and parity cases. No live external APIs are involved.

## Usage Examples

```sh
noko-pdf-reader text document.pdf --pages 1-3
noko-pdf rotate document.pdf --pages 1 --degrees 90 --output rotated.pdf
```

## References

- `target/IMPL-07/p7-decisions.md`, D-P11-PDF and D-P11-PDF-RATIFY.
- `design-docs/specs/design-plugins-social-web-apple.md`, anydoc and Apple sections.
- `design-docs/references/README.md` for external references.
