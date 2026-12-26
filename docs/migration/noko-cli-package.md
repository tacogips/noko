# noko-cli-package: build, install, upgrade and roll back the command with Homebrew

Status: implemented (section 11), type checked only. No build, test, check case or mutant was run.
Slice N59, CLI part only; the signed app part of N59 stays open. Base `eb1e6b2`. Rust reference `3c7ee38`
(`packaging/homebrew/units.toml`, `crates/tooling/noko-release-units`). The app cask follows the app slice.
Nothing here publishes, signs with an identity, or runs the real Homebrew.

## 1. Verified gap

| Fact | Evidence |
| --- | --- |
| There is no packaging code or task | No `packaging` directory. `mise.toml` has no archive, formula or release task; "homebrew" occurs only in `AGENTS.md`, a skill and inventories |
| The product build has no version | `odin/aicli/types.odin:18` is `VERSION :: #config(NOKO_VERSION, "0.0.0-dev")`. No task sets `NOKO_VERSION`. The Rust root file `VERSION` (`0.1.0`) is gone |
| `noko --version` and `noko version` print the same line, `noko <VERSION> (odin)` | `odin/aicli/render.odin:125-127`, `odin/cmd/noko/local_main.odin:182-183` |
| The command is two programs | `noko storage` starts `noko-storage` from the directory of its own `realpath` (`odin/storagecli/child_darwin.odin:53-79`). That file must be regular, owned by the user or root, and not writable by group or others (`:85-101`) |
| A Homebrew link is safe for that lookup | `realpath` resolves `PREFIX/bin/noko` into the keg, where `noko-storage` lies beside it |
| Rust had a catalog, a validator and a renderer, but no archive builder and no installation test | `render.rs`, `validate.rs`, `tests/release.rs`. The two shell scripts of `impl-plans/active/p0-release-supply-chain.md` Task 3 are not in the tree |

Every native library the product names is a macOS system library or linked statically (SQLite). Section 4 checks this in each built file.

### Homebrew rules this design relies on

Read, without running it, in the local Homebrew source at `85fe47908f`:

- An archive with one top directory is entered before `install` runs (`download_strategy/abstract_download_strategy.rb:117-131`).
- The version is read from `releases/download/v<version>/` (`version.rb:410`). An equal explicit `version` line is an audit problem (`resource_auditor.rb:104-106`).
- A versioned formula must use `keg_only :versioned_formula`, not `conflicts_with` (`rubocops/conflicts.rb`).
- Such a formula is not linked at installation when a sibling is installed (`formula_installer.rb`, `auto_link_versioned_keg_only?`).
- `brew link` of either sibling first unlinks the other one (`cmd/link.rb`, `Unlink.unlink_link_overwrite_formulae`).
- `depends_on macos: :NAME` is not satisfied on Linux (`requirements/macos_requirement.rb:110`).
- Files in `bin` become mode 0555 (`cleaner.rb`).

## 2. User journey

Maintainer, on the target machine:

```text
mise run release:cli
```

This reads `VERSION`, builds both programs and writes into `.raven/dist`:

```text
noko-0.1.0-darwin-arm64.tar.gz
noko-0.1.0-darwin-arm64.tar.gz.sha256
Formula/noko.rb          the stable formula
Formula/noko@0.1.0.rb    the same release under a permanent name
```

Uploading the archive to the release `v0.1.0` and committing both formulas to the tap are separate, authorised steps of the `homebrew-release` skill.

User:

```text
brew install tacogips/tap/noko            install
brew upgrade noko                         upgrade
brew install tacogips/tap/noko@0.1.0      roll back: fetch the old release beside the new one
brew link noko@0.1.0                      ... and switch to it
brew link noko                            return to the current release
```

The old release is downloaded and verified before the switch, so a failed download leaves the current command in place. Homebrew never touches `~/.noko`. Rolling back changes the program, not the data; see section 9.

## 3. Invariants

- **I1 Complete.** An archive holds exactly the directory `bin` and the unit's binaries and companions, each once, as regular files of mode 0755. Anything else is refused when writing and when reading.
- **I2 Portable.** Each program is a thin 64-bit Mach-O executable for its target, carries a code signature load command, and loads libraries only from `/usr/lib/` and `/System/Library/`.
- **I3 Right version.** The tool runs each main binary with the version command before archiving it. Output, exit status and version must match exactly. A build that lacks the define prints `0.0.0-dev` and is refused.
- **I4 Same bytes.** Equal inputs give equal archives. A published archive, checksum or versioned formula is never replaced by different bytes. A repeat reports `unchanged`.
- **I5 True formula.** The checksum, target and oldest macOS version in a formula come from the archive file itself, after its `.sha256` file was compared. No flag supplies them.
- **I6 Reversible.** After install, upgrade, rollback and return, the linked command prints the expected version and finds its companion of the same release. A failed step leaves the earlier command linked and working.

## 4. Packages and public API

| Package | Role | May import |
| --- | --- | --- |
| `odin/packaging` (new) | Pure: catalog, versions, Mach-O check, archive bytes, formula text. No file, process or clock | `core`, `odin/configtoml` |
| `odin/cmd/noko-release` (new) | The maintainer tool: arguments, files, the version run | `core`, `odin/packaging` |

`noko` does not import either. The tool is separate because users never need it and it must not grow the product.

`odin/packaging`:

```odin
MAX_CATALOG_BYTES :: 256 * 1024
MAX_IMAGE_BYTES   :: 512 * 1024 * 1024 // one program
MAX_ARCHIVE_BYTES :: 512 * 1024 * 1024
MAX_UNITS         :: 64
MAX_NAMES         :: 16 // binaries and companions of one unit together

Target  :: enum u8 {Darwin_Arm64, Darwin_X64}
Targets :: bit_set[Target; u8]

Error :: enum u8 {
	None, Too_Large, Out_Of_Memory,
	Catalog_Syntax, Catalog_Field, Catalog_Rule, Unknown_Unit, Unknown_Formula, Unsupported_Target,
	Bad_Version,
	Image_Format, Image_Target, Image_Library, Image_Unsigned, Image_System,
	Archive_Format, Archive_Member,
	Checksum_Format, Checksum_Mismatch,
}

Unit :: struct {
	name:                          string,
	binaries, companions:          []string,
	formulas:                      []string,
	targets:                       Targets,
	version_command, version_line: string,
	description, homepage, license: string,
}
Catalog :: struct {release_url: string, units: []Unit}
Os_Version :: struct {major, minor: u16}
Member :: struct {name: string, data: []u8} // borrowed from the caller
Pin :: struct {target: Target, sha256: string, min_os: Os_Version}

error_name     :: proc(e: Error) -> string // snake case, stable
target_name    :: proc(t: Target) -> string // "darwin-arm64", "darwin-x64"
valid_version  :: proc(v: string) -> bool
parse_catalog  :: proc(text: string, allocator: mem.Allocator) -> (Catalog, Error)
find_unit      :: proc(c: ^Catalog, name: string) -> (^Unit, Error)
formula_unit   :: proc(c: ^Catalog, formula: string) -> (^Unit, Error)
version_output :: proc(u: ^Unit, version: string, allocator: mem.Allocator) -> (string, Error) // with LF
archive_name   :: proc(u: ^Unit, version: string, t: Target, allocator: mem.Allocator) -> (string, Error)
formula_file   :: proc(formula, version: string, pinned: bool, allocator: mem.Allocator) -> (string, Error)
inspect_image  :: proc(image: []u8, t: Target) -> (Os_Version, Error)
write_archive  :: proc(u: ^Unit, t: Target, members: []Member, allocator: mem.Allocator) -> ([]u8, Error)
read_archive   :: proc(u: ^Unit, t: Target, data: []u8, allocator: mem.Allocator) -> (Os_Version, Error)
checksum_text  :: proc(data: []u8, name: string, allocator: mem.Allocator) -> (string, Error)
check_checksum :: proc(text, name: string, data: []u8) -> (sha256: string, err: Error) // borrows from text
render_formula :: proc(c: ^Catalog, formula, version: string, pins: []Pin, pinned: bool, allocator: mem.Allocator) -> (string, Error)
```

### Catalog

`packaging/homebrew/units.toml` keeps its Rust path and form. It lists only what the Odin tree can build:

```toml
# Release catalog of the Odin build. Each unit is one archive. See docs/migration/noko-cli-package.md.
release_url = "https://github.com/tacogips/noko/releases/download"

[[units]]
name = "noko"
kind = "formula"
binaries = ["noko"]
companions = ["noko-storage"]
formulas = ["noko"]
targets = ["darwin-arm64"]
version_command = "--version"
version_line = "noko {version} (odin)"
description = "Workflow orchestration and plugin runtime CLI"
homepage = "https://github.com/tacogips/noko"
license = "MIT"
```

The parser refuses an unknown key, a missing key, a wrong type and an empty string (`Catalog_Field`). `companions` alone may be absent or empty. Rules (`Catalog_Rule`):

- Unit names, binaries with companions, and formulas are each unique over the catalog. Names match `[a-z][a-z0-9]*(-[a-z0-9]+)*`, at most 64 bytes.
- `kind` is `formula`. `cask` is refused until the app exists.
- Binaries and formulas correspond one to one by name, as in Rust. A companion has no formula; it is installed with each formula of its unit.
- At least one target, none repeated. A Linux target is `Unsupported_Target`.
- `version_line` contains `{version}` exactly once.
- `description` is at most 80 bytes. No name or description contains `gateway` in any case (Rust rule D12).
- `release_url` and `homepage` start with `https://` and contain only printable ASCII without spaces, quotes or backslashes. `release_url` has no trailing slash.
- No string contains a control character.

### Version

Three decimal numbers joined by dots, each 1 to 9 digits, no leading zero except `0` itself. This also makes the version safe in file names and URLs.

### Program check

All reads are bounds checked; an offset or size outside the slice is `Image_Format`.

| Bytes | Meaning | Rule |
| --- | --- | --- |
| 0, u32 | magic | `0xfeedfacf`. A universal file is refused |
| 4, u32 | CPU | `0x0100000c` arm64, `0x01000007` x64, else `Image_Target` |
| 12, u32 | file type | 2, executable |
| 16, 20, u32 | command count and total size | count 1 to 4096; the total fits after the 32-byte header |
| from 32 | commands: u32 kind, u32 size | size at least 8, a multiple of 8 and inside the rest; the sizes add up to the total |
| kinds `0xc`, `0x20`, `0x80000018`, `0x8000001f`, `0x80000023` | library | size at least 24; the u32 at +8 is the name offset, 24 to size-1; the name ends in NUL inside the command. Other than the two system prefixes, or with a `..` part: `Image_Library` |
| kind `0x32` | build version | exactly one, size at least 24, u32 at +8 is 1 (macOS), u32 at +12 is `major<<16 \| minor<<8 \| patch`. Missing or repeated: `Image_System` |
| kind `0x1d` | code signature | exactly one, else `Image_Unsigned` |

The signature is the ad-hoc one the linker makes. The tool never signs. An arm64 program without it does not start.

### Archive

Use `core:archive/tar` with `{compression = .Deflate, format = .Ustar, deterministic = true}` on a `bytes.Buffer` stream. Order: `bin`, then binaries, then companions, in catalog order. The caller's members must have the same names in the same order. Every member passes `inspect_image`. `write_archive` calls `read_archive` on its result before returning it.

`read_archive` opens the bytes with `tar.open_from_bytes`. It requires gzip, the exact member order, types and modes, no extended metadata, a size within `MAX_IMAGE_BYTES` before extraction, and no iterator error at the end. It returns the highest `min_os` of the programs.

The single top directory is required, not style: Homebrew enters it, so `bin.install "noko"` finds the file. A second top entry, such as a licence file, would break installation.

### Formula

Exact stable text for version `0.1.0`, target arm64, `min_os` 11.0 and a checksum of 64 `a`:

```ruby
class Noko < Formula
  desc "Workflow orchestration and plugin runtime CLI"
  homepage "https://github.com/tacogips/noko"
  license "MIT"
  depends_on arch: :arm64
  depends_on macos: :big_sur
  on_macos do
    on_arm do
      url "https://github.com/tacogips/noko/releases/download/v0.1.0/noko-0.1.0-darwin-arm64.tar.gz"
      sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    end
  end
  def install
    bin.install "noko", "noko-storage"
  end
  test do
    assert_equal "noko #{version} (odin)\n", shell_output("#{bin}/noko --version")
  end
end
```

The pinned form differs in the class name, `NokoAT010`, and in the line `  keg_only :versioned_formula` after `license`.

- Class name: first letter upper case; a letter or digit after `-` or `.` upper case with the separator dropped; `@` before a digit becomes `AT`.
- `depends_on arch: :arm64` or `:x86_64` appears when the unit has one target. With two targets there is no such line, and `on_arm` comes before `on_intel`.
- `pins` must hold every catalog target once and nothing else (`Unsupported_Target`). A checksum is 64 lower-case hexadecimal digits.
- The macOS name comes from the highest major version of the pins: 11 `big_sur`, 12 `monterey`, 13 `ventura`, 14 `sonoma`, 15 `sequoia`, 26 `tahoe`. A minor version above 0 names the next release in this list, because Homebrew compares majors here. 10 or older counts as 11. Anything newer, or a minor above 0 on 26, is `Image_System`.
- Strings use the Rust escapes for `\`, `"`, `#`, LF and CR. Only `#{version}` and `#{bin}`, written by the renderer, are interpolations.

### Tool

```text
noko-release check   --catalog FILE
noko-release archive --catalog FILE --unit NAME --version V --bin-dir DIR --out-dir DIR
noko-release formula --catalog FILE --formula NAME --version V --dist DIR --out-dir DIR [--pinned]
```

Each flag is given once, in any order, as two words. No prompt, no network. The only environment variable read is `TMPDIR`, by `archive`, for its workspace. The target of `archive` is the machine the tool was compiled for, because I3 has to run the program. Exit 0 success, 1 refusal or failure, 2 usage. One tab separated line on standard output:

```text
catalog	units=1	binaries=1	companions=1	formulas=1
archive	noko-0.1.0-darwin-arm64.tar.gz	<sha256>	<bytes>	written|unchanged
formula	noko.rb	<sha256>	<bytes>	written|unchanged
```

Errors go to standard error as `noko-release: error: <name>: <subject>`, where the name is `error_name` or one of `usage`, `read`, `write`, `exists`, `version_run`, `changed`, `cleanup`, `workspace`, `close`, and the subject is a flag, file, directory or program name.

**Workspace.** The stage lives in the directory named by `TMPDIR`, never in the input or output directory. It must exist, not be a link as its last name, belong to the user running the tool, give group and others no permission (POSIX mode; ACLs are not examined) and differ by device and inode from `--bin-dir` and `--out-dir`. Otherwise the command fails with `workspace` before anything is written. This is the trust boundary: only this user's processes can change names there, and they are trusted not to replace the new stage before the tool records its identity. `release:cli` passes a fresh private run directory.

**Version run.** After the capture, create `.stage.<pid>` in the workspace (mode 0700, never an existing one), record its no-follow identity, open it and require that the opened directory and the name still have that identity (`changed` otherwise, and nothing is written or removed). Hold the workspace and stage directories by descriptor, write every captured binary and companion into the stage with mode 0700 and remember the identity of each file as soon as it is created. The input directory is not read again, and the same bytes are archived. Each binary is started as `./<binary> <version_command>` with the held stage as working directory, standard output in the new file `.probe` inside the stage, standard input and error on `/dev/null`, and the environment `LC_ALL=C` only. Wait 10 seconds; on timeout kill, then wait again to reap. Require a normal exit 0 and at most 256 bytes equal to `version_output`. Before each start and after each wait the stage name must still be the held directory and every member the created file with the captured content, else the command fails with `changed`. A failed close of a compared member, of the captured output or of the parent's `/dev/null` fails it with `close`: each descriptor is closed once, a started program is still waited for, the stage is still removed and nothing is published. The first failure is the one reported.

**Stage removal** happens before anything is published and on every outcome. Only files and the empty directory that this command created, confirmed by identity after capturing each under another name, are removed. Anything else, such as a replacement or an unexpected child, is left in place and reported as `noko-release: warning: stage retained: <path>` or `stage moved or changed, location unknown: <path>`. A removal that leaves something fails the command with `cleanup`, unless an earlier failure is already being reported. The output directory receives only the two publications.

**Publishing** (`publish(dir, name, data, replace) -> (Outcome, Fault)`): `name` is one plain component. Open `dir` once and hold it through comparison and publication. Make the private directory `.<name>.<pid>.tmp` (mode 0700) below it, hold it, and create `stage` in it with `O_CREAT`, `O_EXCL` and `O_NOFOLLOW`; loop over short writes, `fsync`, `close`, and check each result. Every step after the two opens goes through the held descriptors, never through a reconstructed path.

- `replace = false`: `linkat` the staged file to the final name, which cannot overwrite. If the name exists, compare it with the new bytes: equal is `unchanged`, different is `exists`. Equal means a regular file seen without following a link, the same device and inode once opened, the expected size, the same bytes and then end of file, so a file that is exchanged or grows during the comparison is not equal. A compared file that does not close is reported as a warning.
- `replace = true`: an equal existing file is `unchanged` and nothing is staged; else `renameat`. Only the stable formula uses it.
- The staged file is removed on every path that did not consume it. The private directory is removed only as a verified empty directory captured under an unused name. Where another user may change names in the output directory (group or other write without the sticky bit, or another owner), it is left and reported as `noko-release: warning: staging retained: <path>`.

`archive` publishes the archive first and the checksum file second. After a crash between them, a repeat with the same programs finds the archive unchanged and adds the checksum. `formula` refuses a missing checksum file. A checksum file is `<hex>  <archive name>` and LF, which `shasum -a 256 -c` accepts.

## 5. Ownership and failure

- `main` owns one `virtual.Arena` for the whole run and passes its allocator. All results of `odin/packaging` live in the allocator they were given; the package frees only its tar reader, writer, iterator and buffers.
- `configtoml.parse_toml` has no destroy procedure and does not report allocation failure. Therefore `parse_catalog` states that it needs an arena, checks the size before parsing, and is given one by every caller and test.
- `write_archive` returns an exact copy with `slice.clone`, or keeps the buffer's array alive in the arena. It must not return `buf[:]` of a heap array it cannot free.
- The tar iterator's `File_Info` strings die at the next `iterate`. Compare them at once.
- Peak memory is about the programs plus the archive plus one extracted program. This is a maintainer tool; files are read whole after a size check on the open descriptor, and one byte more than the size is requested to notice growth.
- No thread, lock or foreign callback is added.

| Failure | Result |
| --- | --- |
| Program missing, a link, not executable or over the limit | `read` or `too_large`, nothing written |
| Program wrong for the target, not portable or unsigned | the image error, nothing written |
| Wrong version, other output, non-zero exit, timeout | `version_run`, no archive |
| Same name with other bytes in the output | `exists`, old file untouched. Raise the version or remove the unpublished file by hand |
| Archive altered after its checksum | `checksum_mismatch`, no formula |
| Disk full or a failed sync, close or link | `write`, the final name is absent or unchanged |

## 6. Differences from Rust

| Rust | Here | Reason |
| --- | --- | --- |
| 25 units, 61 binaries, exact counts, `plugin_dir`, `tier_forbids`, checks against `bins/` and `noko-plugin.toml` | One unit, no counts, those keys refused | The other programs do not exist in Odin; connectors run inside `noko connector`. A catalog that lists them would be false |
| Formula installs one binary | It also installs companions | Without `noko-storage`, `noko storage` fails |
| URL `<base>/<version>/<file>` | `<base>/v<version>/<file>` | Releases are tagged `vX.Y.Z` (Rust architecture section 6 and its own cask), so the Rust URL would not resolve |
| Explicit `version` line | None | Homebrew reads it from the tag; a second one fails `brew audit` |
| No homepage, licence, system or CPU condition | Rendered | A strict audit asks for the first; the others stop an installation that cannot start |
| `test do` only runs the program | It compares the version line | A wrong build passed before |
| Checksums come from the caller | They come from the archive file | I5 |
| Any text is a version | Three numbers | Safe names, and one class name rule |
| Linux targets | Refused by name | 1.0 supports only macOS arm64 (`docs/platform-support.md` at `3c7ee38`). x64 can be rendered but is not in the catalog, because no x64 build was tested |
| Cask renderer | Not ported | The app part follows the app |
| Vulnerability triage of Cargo advisories | Not ported | There is no Cargo tree |

## 7. Models and proofs

None is planned. The product code has no state that outlives a call. `publish` has two outcomes decided by one atomic system call, and tests reach each. Installation state belongs to Homebrew: a Quint model would describe our reading of Homebrew, not our code. The checked arithmetic is comparison of offsets with lengths; the unit tests cover its edges. The fake brew of section 8 plays the state part by executing the real formula.

## 8. Checks

### Unit tests

`odin/packaging/packaging_test.odin` (`#+test`), 12 tests. Programs are byte arrays built by a test helper from the table in section 4, not by production code.

| Test | Expectation |
| --- | --- |
| `versions` | accepts `0.1.0`, `10.20.30`, `999999999.0.0`; refuses empty, `1.0`, `1.0.0.0`, `v1.0.0`, `01.0.0`, `1.0.0-rc1`, `1..0`, `1.0.0/`, a 10-digit part |
| `catalog_accepts_shipped_file` | `#load` of `packaging/homebrew/units.toml`; each field of section 4 |
| `catalog_refuses` | one text per rule and per missing, unknown and wrongly typed key, with the exact error |
| `image_accepts` | arm64 and x64, libraries `/usr/lib/libSystem.B.dylib` and `/System/Library/Frameworks/PDFKit.framework/PDFKit`, `0x000b0000` gives 11.0 |
| `image_refuses` | each row of the table, with `@rpath/libraven.dylib`, `/opt/homebrew/lib/x.dylib`, `/usr/lib/../local/x.dylib`, a name without NUL, a command of size 0 and one past the end |
| `image_every_prefix` | every shorter prefix of a valid program up to the end of its commands is refused without a bounds failure |
| `archive_is_reproducible` | two writes are equal; gzip time bytes 4 to 7 are zero |
| `archive_members_exact` | archives made with `core:archive/tar` directly: missing, extra, repeated, reordered, link, mode 0777, second top entry; each `Archive_Member` |
| `archive_truncated` | cut inside the last member and before the gzip trailer: `Archive_Format` |
| `checksum_file` | SHA-256 of `abc` is `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad`; other name, upper case, missing LF and changed data are refused |
| `formula_text` | both exact texts of section 4, written out in the test; two targets; min version 11.0, 14.2, 26.0, 26.1, 27.0 |
| `formula_escapes` | a description `a"b#{c}\d` renders as `"a\"b\#{c}\\d"` |

`odin/cmd/noko-release/release_test.odin` (`#+test`), 4 tests in a private directory under `TMPDIR`: `arguments` (missing, repeated, unknown, valueless flags), `publish_new_and_same`, `publish_never_replaces` (old bytes intact, no temporary file left), `publish_replaces_stable`.

### Installation with a fake brew

`tests/cli_package/brew.rb` runs with `/usr/bin/ruby --disable-gems`. It evaluates the rendered formula as Ruby, so a syntax error or an unknown word fails. It is written from the rules in section 1, never from the renderer:

```text
ruby brew.rb PREFIX ASSETS install|upgrade|link|unlink|uninstall|test|list NAME
```

- Formulas are read from `PREFIX/tap/Formula/NAME.rb`, with the class name computed as in `formulary/load.rb:129-135`.
- A URL must start with `https://github.com/`. The rest is a path below `ASSETS`. There is no network code.
- `install` checks SHA-256, unpacks with `/usr/bin/tar` in a new directory, applies the single directory rule, runs `install`, refuses an empty keg, sets mode 0555, moves the keg to `PREFIX/Cellar/NAME/VERSION` and links relative symlinks into `PREFIX/bin`. A failure before the move leaves no keg.
- A present file at a link path that does not belong to a sibling is an error. Linking first unlinks the sibling.
- A keg-only versioned formula is not linked at installation while a sibling is installed.
- `upgrade` installs the new keg before it unlinks the old one, then removes the old keg.
- `depends_on` with an unknown key, another CPU or a newer macOS than the host refuses.
- `test` runs the block with a private `HOME`. `shell_output` requires exit 0.

`tests/cli_package/check.py TOOL FIXTURES PRODUCT WORK` runs these cases. Children get a private `HOME`, `TMPDIR` and a `PATH` of `/usr/bin:/bin`. It never looks for the real `brew`, and it refuses a prefix outside its work directory.

`FIXTURES` holds builds of `tests/cli_package/fixture`, a small program that prints the version line: `0.1.0`, `0.2.0`, `dev` (no define), `hang`, `fail` (right text, exit 3) and `chatty` (one extra line). `PRODUCT` holds real `noko` builds of `0.1.0` and `0.2.0`, and `noko-storage`.

| Case | Expectation, from an independent source |
| --- | --- |
| `archive_bytes` | Python `tarfile`, `gzip` and `hashlib`: names, order, modes, zero times and owners, equal content and checksum; `shasum -a 256 -c` accepts |
| `archive_repeat` | second run `unchanged`, same inode; changed program: `exists`, exit 1, old bytes kept |
| `archive_crash` | checksum file removed: a repeat restores it; other files unchanged |
| `version_run` | `dev`, `hang`, `fail` and `chatty` give `version_run`, exit 1 and an output directory without any file; `hang` leaves no process |
| `signal_authority` | scripted process groups: only "no such group" passes after completion, no terminating signal follows a reap, and a timeout kills and reaps the still owned leader within bounds |
| `archive_tampered` | one changed byte: `checksum_mismatch`, no formula file |
| `formula_files` | names `noko.rb` and `noko@0.1.0.rb`; `ruby -c` accepts; the pinned file is not replaceable, the stable one is |
| `libraries` | `/usr/bin/otool -L` on both real programs lists only the two system prefixes |
| `journey` | real builds. Install 0.1.0: `PREFIX/bin/noko --version` prints it. Upgrade to 0.2.0. Install `noko@0.1.0`: still 0.2.0. Link it: 0.1.0. Link `noko`: 0.2.0. After each step `test` passes, and the companion is found beside the resolved program with mode 0555 |
| `storage_after_rollback` | with 0.1.0 linked again, `noko storage put` and `get` through `PREFIX/bin/noko` return 70000 equal bytes |
| `bad_download` | upgrade with a damaged asset fails; the old version stays linked and `test` passes. The same for installing `noko@0.1.0` |
| `foreign_file` | a file the user placed at `PREFIX/bin/noko` is kept and linking fails |
| `data_untouched` | a marker tree in `HOME/.noko` has the same names, bytes, modes and times after `journey` |

`storage_after_rollback` imports `tests/storage_soko/local/run.py`, sets its `RUN_DIR` and `POISON` to private directories, and uses `Case`, `cli(tree, "put", G(), noko=<prefix>/bin/noko, ...)`.

### Mutation controls

`tests/cli_package/mutations.py WORK` follows `tests/custom_models/mutations.py`: a private copy, one anchor that occurs exactly once, a clean run first and last. Each mutant must compile and fail in the named place only.

| Mutant | Must fail |
| --- | --- |
| M1 companions left out of `bin.install` | `formula_text`, and `companion_fixture`, the `journey` steps with fixture programs |
| M2 `keg_only` line left out | `formula_text`, and `companion_fixture` at "still 0.2.0" |
| M3 library prefix check always true | `image_refuses` |
| M4 URL without `v` | `formula_text`, and `companion_fixture` at the first download |
| M5 `publish` renames instead of linking | `publish_never_replaces`, `archive_repeat` |
| M6 version run result ignored | `version_run` |

`companion_fixture` is `journey` with fixtures, so mutants need no product build. It also runs in the normal check.

### Task

Add `"verify:cli-package"` at the end of `[tasks.test] depends`, and at the end of `mise.toml`:

```toml
[tasks."release:cli"]
description = "Build the release archive, its checksum and both formulas of the noko command in .raven/dist. Publishes and signs nothing"
depends = ["builds:prepare", "build:hako-sqlite", "build:http-tls", "build:noko-storage"]
run = '''
set -eu
version=$(cat VERSION)
catalog=packaging/homebrew/units.toml
mkdir -p .raven/dist/Formula
work=$(mktemp -d .raven/noko-release.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
odin build odin/cmd/noko -o:speed -define:NOKO_VERSION="$version" -out:"$work/noko"
cp .raven/bin/noko-storage "$work/noko-storage"
odin build odin/cmd/noko-release -o:none -out:"$work/noko-release"
"$work/noko-release" archive --catalog "$catalog" --unit noko --version "$version" --bin-dir "$work" --out-dir .raven/dist
"$work/noko-release" formula --catalog "$catalog" --formula noko --version "$version" --dist .raven/dist --out-dir .raven/dist/Formula
"$work/noko-release" formula --catalog "$catalog" --formula noko --version "$version" --dist .raven/dist --out-dir .raven/dist/Formula --pinned
'''

[tasks."verify:cli-package"]
description = "Command package: catalog, portable reproducible archive, formulas run by a fake brew, install, upgrade, rollback and return with real builds, refusals and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/packaging --require odin/configtoml --forbid vendor --forbid odin/cmd
python -B "$deps" odin/cmd/noko-release --require odin/packaging --forbid vendor --forbid odin/cmd/noko --forbid odin/aicli
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  odin test odin/packaging $opts -o:"$mode" -out:"$work/$mode/packaging-tests"
  odin test odin/cmd/noko-release $opts -o:"$mode" -out:"$work/$mode/release-tests"
done
odin build odin/cmd/noko-release -vet -o:"$check_tool" -out:"$work/noko-release"
fixtures="$work/fixtures"
product="$work/product"
mkdir -p "$fixtures" "$product/0.1.0" "$product/0.2.0"
python -B tests/cli_package/fixtures.py "$fixtures"
odin build odin/cmd/noko-storage -o:"$check_tool" -out:"$product/0.1.0/noko-storage"
cp "$product/0.1.0/noko-storage" "$product/0.2.0/noko-storage"
for version in 0.1.0 0.2.0; do
  odin build odin/cmd/noko -o:"$check_tool" -define:NOKO_VERSION="$version" -out:"$product/$version/noko"
done
python -B tests/cli_package/check.py "$work/noko-release" "$fixtures" "$product" "$scratch/cases"
python -B tests/cli_package/mutations.py "$scratch/mutations"
'''
```

`scripts/verify_check_modes.py` reads every task. Add one line to its `EXEMPTIONS`:

```python
    *exempt("release:cli", "R1 R4", "the release build that users install"),
```

An unquoted `-define:NOKO_VERSION=0.1.0` was checked with `odin check` and `#assert`: the constant is the string `0.1.0`. With quotes inside the value it is not.

## 9. Left open

| Open | Reason |
| --- | --- |
| Signed app, cask, DMG, notarization | Follows the app slice. `kind = "cask"` is refused by name until then |
| Developer ID signature for the command | Needs a real identity. The linker's ad-hoc signature is enough for a file that Homebrew downloads |
| Publishing, `brew audit`, `brew install` with the real Homebrew | Outside the authority of this slice. Do them with the `homebrew-release` skill before the first release. The fake brew shows that the formula agrees with the rules read in section 1, not that Homebrew accepts it |
| Data after a rollback | Homebrew restores the program only. If a newer release changes a stored format, the older one may refuse that data. Releases that do so need a note and a backup step; no such pair exists yet |
| `brew upgrade` while the old version is linked | Its effect on the link was not established from the source |
| macOS x64 and Linux | No tested build |
| Licence file | The Rust `Cargo.toml` says MIT, but neither tree contains a licence text. The owner should add one before publishing |
| A LICENSE or completions inside the archive | Needs a second directory level, see section 4 |

Gekko gaps: none; no window or Metal code. Code duplicated between Emaki and Bukko: none seen here.

## 10. Implementation instructions

Read the owner's safety guide first. In the build-free phase only `odin check` and the type check script may run.

1. Add `VERSION` with `0.1.0` and LF, and `packaging/homebrew/units.toml` from section 4.
2. `odin/packaging/catalog.odin`: types, names, errors, parser and rules. Use `configtoml.parse_toml` after a size check and `utf8.valid_string`. Read tables with `table_get`; compare the key set to a fixed list to find unknown keys. Report the first error in file order.
3. `odin/packaging/image.odin`: a private `u32_at(data, at) -> (u32, bool)` that tests `at <= len(data) - 4` after `len(data) >= 4`. Slice the command area once, then walk it with a remaining length. Do not add an untrusted value to an offset before comparing it with the remaining length.
4. `odin/packaging/archive.odin`: `write_archive`, `read_archive`, names, checksum. Close the writer, reader and iterator with `defer`; call `tar.commit` before the return and check it. Map allocator errors to `Out_Of_Memory`, all other tar errors to `Archive_Format`. Check `len` of the finished archive against `MAX_ARCHIVE_BYTES`.
5. `odin/packaging/formula.odin`: `render_formula`, `formula_file` and the private class name and quote procedures. Do not build Ruby text with `fmt` format strings, because `{` is a placeholder there; use `strings.Builder` and check its writes as the package does elsewhere.
6. `odin/packaging/packaging_test.odin` with the 12 tests. Give `parse_catalog` an arena and destroy it. Write expected texts by hand.
7. `odin/cmd/noko-release/main.odin` (arguments, three commands, output) and `files.odin` (`read_bounded`, `publish`, `run_version`). Open program files without following links and require a regular file. Never return through `os.exit` while a temporary file or child exists: let the commands return an exit code to `main`.
8. `odin/cmd/noko-release/release_test.odin` with the 4 tests.
9. `tests/cli_package/fixture/main.odin`: `VERSION :: #config(FIXTURE_VERSION, "0.0.0-dev")` and `MODE :: #config(FIXTURE_MODE, 0)` with 1 hang for 60 seconds, 2 exit 3, 3 extra line. `fixtures.py` builds the six variants with at most two at once and `check_modes.tool()`, each into its own directory as both `noko` and `noko-storage`.
10. `tests/cli_package/brew.rb` from section 8 and the Homebrew rules of section 1. Use only the Ruby 2.6 standard library.
11. `tests/cli_package/check.py`: one function per case, a `--only NAME` option, a summary with the number of cases, exit 1 on any failure or if no case ran. Copy fixtures before changing them.
12. `tests/cli_package/mutations.py`. Verify by reading that every anchor occurs once.
13. `mise.toml`: the two tasks and the entry in `[tasks.test] depends`; change no other task. Add the exemption line of section 8.
14. `ODIN-PACKAGES.md`: three sentences on `odin/packaging` and the tool. `docs/migration/noko-cli-package.md`: update the status line and list deviations.
15. Run `odin check odin/packaging -vet -no-entry-point`, `odin check odin/cmd/noko-release -vet`, `odin check tests/cli_package/fixture -vet`, the safety check and the type check script. In `notes/implementation.md` list every test, case and mutant as NOT RUN. Likely trouble in the build phase: the Ruby fake brew, the code signature command in `-o:none` builds, and the time of the two product builds.

## 11. Implementation and deviations

Sections 1 to 10 are built as written, with these differences.

| Design | Built | Reason |
| --- | --- | --- |
| Signature load command: exactly one | Also size 16, and its data is not empty and lies in the file | An empty placeholder is not a signature (design review note) |
| `parse_catalog` rules | An empty `binaries`, `formulas`, `targets` or `units` list is `Catalog_Field` | It reads as a missing value |
| Fake brew rules | It does not refuse a versioned formula without `keg_only` | Homebrew installs one; refusing it would hide what M2 breaks, at "still 0.2.0" |
| `publish(dir, name, data, replace)` | Takes an allocator too | No hidden allocator in the tool |
| Mutants run `odin test` | They build with `-build-mode:test`, then run the binary | A mutant that does not compile is told apart from a killed one |
| `bad_download`, `foreign_file` | Use fixture programs | They test the fake brew's failure order, not the product |

`VERSION`, `packaging/homebrew/units.toml`, `odin/packaging`, `odin/cmd/noko-release`, `tests/cli_package`,
the tasks `release:cli` and `verify:cli-package` and one check-mode exemption are new.

