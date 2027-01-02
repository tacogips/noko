#+test

package packaging

import "core:archive"
import tar "core:archive/tar"
import "core:bytes"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

// Programs are built here from the table of docs/migration/noko-cli-package.md
// section 4, never by production code.

SHIPPED := #load("../../packaging/homebrew/units.toml", string)

@(private = "file")
Spec :: struct {
	cpu:             u32,
	libraries:       []string,
	library_command: u32,
	builds:          int,
	platform:        u32,
	minos:           u32,
	signatures:      int,
	signature_bytes: u32,
	extra:           int, // pseudo random bytes after the signature
}

@(private = "file")
SYSTEM_LIBRARIES := []string{
	"/usr/lib/libSystem.B.dylib",
	"/System/Library/Frameworks/PDFKit.framework/PDFKit",
}

@(private = "file")
good_spec :: proc(cpu: u32 = 0x0100_000c) -> Spec {
	return {
		cpu = cpu,
		libraries = SYSTEM_LIBRARIES,
		library_command = 0xc,
		builds = 1,
		platform = 1,
		minos = 0x000b_0000,
		signatures = 1,
		signature_bytes = 16,
	}
}

@(private = "file")
put_u32 :: proc(data: []u8, at: int, v: u32) {
	data[at] = u8(v)
	data[at + 1] = u8(v >> 8)
	data[at + 2] = u8(v >> 16)
	data[at + 3] = u8(v >> 24)
}

@(private = "file")
add_u32 :: proc(data: ^[dynamic]u8, v: u32) {
	append(data, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

// Header of 32 bytes, then build version (24 bytes), libraries and signature
// commands (16 bytes), then the signature data.
@(private = "file")
build_image :: proc(s: Spec, allocator: mem.Allocator) -> []u8 {
	commands := make([dynamic]u8, allocator)
	count: u32
	for _ in 0 ..< s.builds {
		for v in ([6]u32{0x32, 24, s.platform, s.minos, s.minos, 0}) {
			add_u32(&commands, v)
		}
		count += 1
	}
	for path in s.libraries {
		size := (24 + len(path) + 1 + 7) / 8 * 8
		start := len(commands)
		for v in ([6]u32{s.library_command, u32(size), 24, 0, 0, 0}) {
			add_u32(&commands, v)
		}
		append(&commands, path)
		for len(commands) - start < size {
			append(&commands, 0)
		}
		count += 1
	}
	data_offset := 32 + len(commands) + 16 * s.signatures
	for _ in 0 ..< s.signatures {
		for v in ([4]u32{0x1d, 16, u32(data_offset), s.signature_bytes}) {
			add_u32(&commands, v)
		}
		count += 1
	}
	out := make([dynamic]u8, allocator)
	for v in ([8]u32{0xfeed_facf, s.cpu, 0, 2, count, u32(len(commands)), 0, 0}) {
		add_u32(&out, v)
	}
	append(&out, ..commands[:])
	for _ in 0 ..< s.signature_bytes {
		append(&out, 0x5a)
	}
	state: u32 = 12345
	for _ in 0 ..< s.extra {
		state = state * 1103515245 + 12345
		append(&out, u8(state >> 16))
	}
	return out[:]
}

@(private = "file")
inspect_of :: proc(t: ^testing.T, s: Spec, allocator: mem.Allocator) -> Error {
	_, err := inspect_image_differential(t, build_image(s, allocator), .Darwin_Arm64)
	return err
}

@(private = "file")
shipped :: proc(t: ^testing.T, allocator: mem.Allocator) -> Catalog {
	c, err := parse_catalog(SHIPPED, allocator)
	testing.expect_value(t, err, Error.None)
	return c
}

@(test)
versions :: proc(t: ^testing.T) {
	for v in ([]string{"0.1.0", "10.20.30", "999999999.0.0"}) {
		testing.expectf(t, valid_version(v), "%q is refused", v)
	}
	for v in ([]string{
		"", "1.0", "1.0.0.0", "v1.0.0", "01.0.0", "1.0.0-rc1", "1..0", "1.0.0/", "1000000000.0.0",
		"1.0.", ".1.0", "1.00.0",
	}) {
		testing.expectf(t, !valid_version(v), "%q is accepted", v)
	}
}

@(test)
catalog_accepts_shipped_file :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	c := shipped(t, a)
	testing.expect_value(t, c.release_url, "https://github.com/tacogips/noko/releases/download")
	testing.expect_value(t, len(c.units), 1)
	if len(c.units) != 1 {
		return
	}
	u := c.units[0]
	testing.expect_value(t, u.name, "noko")
	testing.expect_value(t, len(u.binaries), 1)
	testing.expect_value(t, len(u.companions), 1)
	testing.expect_value(t, len(u.formulas), 1)
	if len(u.binaries) == 1 && len(u.companions) == 1 && len(u.formulas) == 1 {
		testing.expect_value(t, u.binaries[0], "noko")
		testing.expect_value(t, u.companions[0], "noko-storage")
		testing.expect_value(t, u.formulas[0], "noko")
	}
	testing.expect_value(t, u.targets, Targets{.Darwin_Arm64})
	testing.expect_value(t, u.version_command, "--version")
	testing.expect_value(t, u.version_line, "noko {version} (odin)")
	testing.expect_value(t, u.description, "Workflow orchestration and plugin runtime CLI")
	testing.expect_value(t, u.homepage, "https://github.com/tacogips/noko")
	testing.expect_value(t, u.license, "MIT")

	line, err := version_output(&u, "0.1.0", a)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, line, "noko 0.1.0 (odin)\n")
	name, name_err := archive_name(&u, "0.1.0", .Darwin_Arm64, a)
	testing.expect_value(t, name_err, Error.None)
	testing.expect_value(t, name, "noko-0.1.0-darwin-arm64.tar.gz")
	_, unit_err := find_unit(&c, "other")
	testing.expect_value(t, unit_err, Error.Unknown_Unit)
	_, formula_err := formula_unit(&c, "other")
	testing.expect_value(t, formula_err, Error.Unknown_Formula)
	stable, _ := formula_file("noko", "0.1.0", false, a)
	pinned, _ := formula_file("noko", "0.1.0", true, a)
	testing.expect_value(t, stable, "noko.rb")
	testing.expect_value(t, pinned, "noko@0.1.0.rb")
}

@(private = "file")
Case :: struct {
	old, new: string, // `old` is replaced once; empty `old` prepends
	want:     Error,
}

@(private = "file")
second_unit :: `
[[units]]
name = "other"
kind = "formula"
binaries = ["other"]
formulas = ["other"]
targets = ["darwin-arm64"]
version_command = "--version"
version_line = "other {version}"
description = "Other"
homepage = "https://example.com"
license = "MIT"
`

@(test)
catalog_refuses :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	long_name := strings.concatenate({`name = "`, strings.repeat("a", 65, a), `"`}, a) or_else ""
	long_text := strings.concatenate({`description = "`, strings.repeat("d", 81, a), `"`}, a) or_else ""
	cases := []Case{
		{"", "x = \"1\"\n", .Catalog_Field},
		{`license = "MIT"`, "license = \"MIT\"\nplugin_dir = \"x\"", .Catalog_Field},
		{`release_url = "https://github.com/tacogips/noko/releases/download"`, "", .Catalog_Field},
		{`name = "noko"`, "", .Catalog_Field},
		{`kind = "formula"`, "", .Catalog_Field},
		{`binaries = ["noko"]`, "", .Catalog_Field},
		{`formulas = ["noko"]`, "", .Catalog_Field},
		{`targets = ["darwin-arm64"]`, "", .Catalog_Field},
		{`version_command = "--version"`, "", .Catalog_Field},
		{`version_line = "noko {version} (odin)"`, "", .Catalog_Field},
		{`description = "Workflow orchestration and plugin runtime CLI"`, "", .Catalog_Field},
		{`homepage = "https://github.com/tacogips/noko"`, "", .Catalog_Field},
		{`license = "MIT"`, "", .Catalog_Field},
		{`name = "noko"`, `name = 1`, .Catalog_Field},
		{`binaries = ["noko"]`, `binaries = "noko"`, .Catalog_Field},
		{`targets = ["darwin-arm64"]`, `targets = [1]`, .Catalog_Field},
		{`license = "MIT"`, `license = ""`, .Catalog_Field},
		{`binaries = ["noko"]`, `binaries = []`, .Catalog_Field},
		{`companions = ["noko-storage"]`, `companions = [""]`, .Catalog_Field},
		{`name = "noko"`, `name = `, .Catalog_Syntax},
		{`license = "MIT"`, "license = \"MIT\"\nlicense = \"MIT\"", .Catalog_Syntax},
		{`kind = "formula"`, `kind = "cask"`, .Catalog_Rule},
		{`name = "noko"`, `name = "Noko"`, .Catalog_Rule},
		{`name = "noko"`, `name = "no--ko"`, .Catalog_Rule},
		{`name = "noko"`, `name = "noko-"`, .Catalog_Rule},
		{`name = "noko"`, long_name, .Catalog_Rule},
		{`binaries = ["noko"]`, `binaries = ["noko", "noko"]`, .Catalog_Rule},
		{`companions = ["noko-storage"]`, `companions = ["noko"]`, .Catalog_Rule},
		{`formulas = ["noko"]`, `formulas = ["other"]`, .Catalog_Rule},
		{`formulas = ["noko"]`, `formulas = ["noko", "other"]`, .Catalog_Rule},
		{`targets = ["darwin-arm64"]`, `targets = ["linux-arm64"]`, .Unsupported_Target},
		{`targets = ["darwin-arm64"]`, `targets = ["darwin-arm64", "darwin-arm64"]`, .Catalog_Rule},
		{`targets = ["darwin-arm64"]`, `targets = ["windows-x64"]`, .Catalog_Rule},
		{`version_line = "noko {version} (odin)"`, `version_line = "noko"`, .Catalog_Rule},
		{`version_line = "noko {version} (odin)"`, `version_line = "{version} {version}"`, .Catalog_Rule},
		{`description = "Workflow orchestration and plugin runtime CLI"`, long_text, .Catalog_Rule},
		{`description = "Workflow orchestration and plugin runtime CLI"`, `description = "An API GateWay"`, .Catalog_Rule},
		{`name = "noko"`, `name = "my-gateway"`, .Catalog_Rule},
		{`description = "Workflow orchestration and plugin runtime CLI"`, `description = "a\tb"`, .Catalog_Rule},
		{`version_command = "--version"`, `version_command = "a\nb"`, .Catalog_Rule},
		{`homepage = "https://github.com/tacogips/noko"`, `homepage = "http://github.com/tacogips/noko"`, .Catalog_Rule},
		{`homepage = "https://github.com/tacogips/noko"`, `homepage = 'https://a"b'`, .Catalog_Rule},
		{`releases/download"`, `releases/download/"`, .Catalog_Rule},
		{`releases/download"`, `releases/down load"`, .Catalog_Rule},
		{`license = "MIT"`, strings.concatenate({"license = \"MIT\"\n", second_unit_with(a, `name = "other"`, `name = "noko"`)}, a) or_else "", .Catalog_Rule},
		{`license = "MIT"`, strings.concatenate({"license = \"MIT\"\n", second_unit_with(a, `kind = "formula"`, "kind = \"formula\"\ncompanions = [\"noko-storage\"]")}, a) or_else "", .Catalog_Rule},
	}
	for c, i in cases {
		text: string
		if c.old == "" {
			text = strings.concatenate({c.new, SHIPPED}, a) or_else ""
		} else {
			testing.expectf(t, strings.count(SHIPPED, c.old) == 1, "case %d: anchor %q", i, c.old)
			text, _ = strings.replace(SHIPPED, c.old, c.new, 1, a)
		}
		_, err := parse_catalog(text, a)
		testing.expectf(t, err == c.want, "case %d (%q): got %v, want %v", i, c.new, err, c.want)
	}

	// Controls: an unchanged second unit, absent or empty companions and an 80
	// byte description are accepted.
	two := strings.concatenate({SHIPPED, second_unit}, a) or_else ""
	_, two_err := parse_catalog(two, a)
	testing.expect_value(t, two_err, Error.None)
	for companions in ([]string{"", "companions = []"}) {
		text, _ := strings.replace(SHIPPED, `companions = ["noko-storage"]`, companions, 1, a)
		_, err := parse_catalog(text, a)
		testing.expect_value(t, err, Error.None)
	}
	exact := strings.concatenate({`description = "`, strings.repeat("d", 80, a), `"`}, a) or_else ""
	text, _ := strings.replace(SHIPPED, `description = "Workflow orchestration and plugin runtime CLI"`, exact, 1, a)
	_, exact_err := parse_catalog(text, a)
	testing.expect_value(t, exact_err, Error.None)

	_, only_url := parse_catalog(`release_url = "https://example.com/r"`, a)
	testing.expect_value(t, only_url, Error.Catalog_Field)
	huge := strings.repeat("#", MAX_CATALOG_BYTES + 1, a) or_else ""
	_, huge_err := parse_catalog(huge, a)
	testing.expect_value(t, huge_err, Error.Too_Large)
}

@(private = "file")
second_unit_with :: proc(a: mem.Allocator, old, new: string) -> string {
	out, _ := strings.replace(second_unit, old, new, 1, a)
	return out
}

@(test)
image_accepts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	arm, arm_err := inspect_image_differential(t, build_image(good_spec(), a), .Darwin_Arm64)
	testing.expect_value(t, arm_err, Error.None)
	testing.expect_value(t, arm, Os_Version{11, 0})
	x := good_spec(0x0100_0007)
	x.minos = 0x000e_0200
	intel, intel_err := inspect_image_differential(t, build_image(x, a), .Darwin_X64)
	testing.expect_value(t, intel_err, Error.None)
	testing.expect_value(t, intel, Os_Version{14, 2})
}

@(test)
image_refuses :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	// Header fields: offset, value, error.
	Patch :: struct {
		at:    int,
		value: u32,
		want:  Error,
	}
	for p in ([]Patch{
		{0, 0xbeba_feca, .Image_Format}, // universal file
		{0, 0xfeed_face, .Image_Format}, // 32 bit
		{4, 0x0100_0007, .Image_Target},
		{12, 6, .Image_Format}, // a library
		{16, 0, .Image_Format},
		{16, 4097, .Image_Format},
		{20, 0xffff_fff8, .Image_Format},
		{36, 0, .Image_Format}, // first command size
		{36, 4, .Image_Format},
		{36, 25, .Image_Format},
		{36, 0x7fff_fff8, .Image_Format},
	}) {
		data := build_image(good_spec(), a)
		put_u32(data, p.at, p.value)
		_, err := inspect_image_differential(t, data, .Darwin_Arm64)
		testing.expectf(t, err == p.want, "offset %d value %x: got %v, want %v", p.at, p.value, err, p.want)
	}
	_, short_err := inspect_image_differential(t, build_image(good_spec(), a)[:31], .Darwin_Arm64)
	testing.expect_value(t, short_err, Error.Image_Format)

	// The commands must add up to the total: one command fewer than counted
	// leaves bytes over, and a larger total than the commands does too.
	over := build_image(good_spec(), a)
	put_u32(over, 16, 3) // there are four commands
	_, over_err := inspect_image_differential(t, over, .Darwin_Arm64)
	testing.expect_value(t, over_err, Error.Image_Format)

	for library in ([]string{
		"@rpath/libraven.dylib",
		"/opt/homebrew/lib/x.dylib",
		"/usr/lib/../local/x.dylib",
		"/usr/local/lib/x.dylib",
		"libx.dylib",
	}) {
		for command in ([]u32{0xc, 0x20, 0x8000_0018, 0x8000_001f, 0x8000_0023}) {
			s := good_spec()
			s.libraries = {library}
			s.library_command = command
			testing.expectf(t, inspect_of(t, s, a) == .Image_Library, "%q with command %x", library, command)
		}
	}

	// The library command of a one library program starts at 56.
	s := good_spec()
	s.libraries = {"/usr/lib/libz.dylib"}
	LIBRARY :: 56
	SIZE :: 48 // 24 + 19 + 1 rounded up to 8
	no_nul := build_image(s, a)
	for i in LIBRARY + 24 ..< LIBRARY + SIZE {
		if no_nul[i] == 0 {
			no_nul[i] = 'x'
		}
	}
	_, nul_err := inspect_image_differential(t, no_nul, .Darwin_Arm64)
	testing.expect_value(t, nul_err, Error.Image_Format)
	for offset in ([]u32{8, 23, SIZE, 0xffff_ffff}) {
		data := build_image(s, a)
		put_u32(data, LIBRARY + 8, offset)
		_, err := inspect_image_differential(t, data, .Darwin_Arm64)
		testing.expectf(t, err == .Image_Format, "name offset %d: got %v", offset, err)
	}
	// A load command of 16 bytes has no room for its fields.
	tiny := good_spec()
	tiny.libraries = {}
	data := build_image(tiny, a)
	put_u32(data, 56, 0xc) // the signature command becomes a library command
	_, tiny_err := inspect_image_differential(t, data, .Darwin_Arm64)
	testing.expect_value(t, tiny_err, Error.Image_Format)

	none := good_spec()
	none.builds = 0
	testing.expect_value(t, inspect_of(t, none, a), Error.Image_System)
	twice := good_spec()
	twice.builds = 2
	testing.expect_value(t, inspect_of(t, twice, a), Error.Image_System)
	other := good_spec()
	other.platform = 2
	testing.expect_value(t, inspect_of(t, other, a), Error.Image_System)
	unsigned := good_spec()
	unsigned.signatures = 0
	testing.expect_value(t, inspect_of(t, unsigned, a), Error.Image_Unsigned)
	double := good_spec()
	double.signatures = 2
	testing.expect_value(t, inspect_of(t, double, a), Error.Image_Unsigned)
	empty := good_spec()
	empty.signature_bytes = 0
	testing.expect_value(t, inspect_of(t, empty, a), Error.Image_Unsigned)
	outside := build_image(good_spec(), a)
	_, outside_err := inspect_image_differential(t, outside[:len(outside) - 1], .Darwin_Arm64)
	testing.expect_value(t, outside_err, Error.Image_Unsigned)
}

@(test)
image_every_prefix :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	data := build_image(good_spec(), a)
	// The signature data is the last 16 bytes, the commands end before it.
	end := len(data) - 16
	for n in 0 ..= end {
		_, err := inspect_image_differential(t, data[:n], .Darwin_Arm64)
		testing.expectf(t, err != .None, "a prefix of %d bytes is accepted", n)
	}
}

@(private = "file")
programs :: proc(a: mem.Allocator, extra := 0) -> []Member {
	storage := good_spec()
	storage.extra = extra
	storage.minos = 0x000e_0200
	out := make([]Member, 2, a)
	out[0] = {"noko", build_image(good_spec(), a)}
	out[1] = {"noko-storage", build_image(storage, a)}
	return out
}

@(private = "file")
Item :: struct {
	path:   string,
	type:   archive.Entry_Type,
	mode:   u32,
	data:   []u8,
	target: string,
}

// An archive written with core:archive/tar directly, in the given order.
@(private = "file")
raw_archive :: proc(t: ^testing.T, items: []Item, compression: archive.Method, a: mem.Allocator) -> []u8 {
	buffer: bytes.Buffer
	bytes.buffer_init_allocator(&buffer, 0, 0, a)
	writer: tar.Writer
	options := tar.Writer_Options{compression = compression, format = .Ustar, deterministic = true}
	err := tar.create_from_stream(&writer, bytes.buffer_to_stream(&buffer), options, a)
	testing.expectf(t, err == nil, "create: %v", err)
	if err != nil {
		return nil
	}
	defer tar.close_writer(&writer)
	for item in items {
		info := archive.File_Info{
			path = item.path,
			type = item.type,
			unix_mode = item.mode,
			size = i64(len(item.data)),
			link_target = item.target,
		}
		entry_err := tar.write_entry_with_info(&writer, info, item.data)
		testing.expectf(t, entry_err == nil, "%s: %v", item.path, entry_err)
	}
	commit_err := tar.commit(&writer)
	testing.expectf(t, commit_err == nil, "commit: %v", commit_err)
	return bytes.buffer_to_bytes(&buffer)
}

@(test)
archive_is_reproducible :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	c := shipped(t, a)
	u := &c.units[0]
	first, first_err := write_archive(u, .Darwin_Arm64, programs(a), a)
	second, second_err := write_archive(u, .Darwin_Arm64, programs(a), a)
	testing.expect_value(t, first_err, Error.None)
	testing.expect_value(t, second_err, Error.None)
	testing.expect(t, len(first) > 18, "no archive")
	if len(first) <= 18 {
		return
	}
	testing.expect(t, string(first) == string(second), "two writes differ")
	testing.expect(t, first[0] == 0x1f && first[1] == 0x8b, "not gzip")
	testing.expect(t, string(first[4:8]) == "\x00\x00\x00\x00", "gzip time is set")
	min_os, read_err := read_archive(u, .Darwin_Arm64, first, a)
	testing.expect_value(t, read_err, Error.None)
	testing.expect_value(t, min_os, Os_Version{14, 2})

	// The caller's members must have the unit's names in its order.
	swapped := programs(a)
	swapped[0], swapped[1] = swapped[1], swapped[0]
	_, swapped_err := write_archive(u, .Darwin_Arm64, swapped, a)
	testing.expect_value(t, swapped_err, Error.Archive_Member)
	_, short_err := write_archive(u, .Darwin_Arm64, programs(a)[:1], a)
	testing.expect_value(t, short_err, Error.Archive_Member)
	_, target_err := write_archive(u, .Darwin_X64, programs(a), a)
	testing.expect_value(t, target_err, Error.Unsupported_Target)
	unsigned := good_spec()
	unsigned.signatures = 0
	bad := programs(a)
	bad[1].data = build_image(unsigned, a)
	_, bad_err := write_archive(u, .Darwin_Arm64, bad, a)
	testing.expect_value(t, bad_err, Error.Image_Unsigned)
}

@(test)
archive_members_exact :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	c := shipped(t, a)
	u := &c.units[0]
	p := programs(a)
	dir := Item{path = "bin", type = .Directory, mode = 0o755}
	noko := Item{path = "bin/noko", type = .Regular, mode = 0o755, data = p[0].data}
	storage := Item{path = "bin/noko-storage", type = .Regular, mode = 0o755, data = p[1].data}
	licence := Item{path = "LICENSE", type = .Regular, mode = 0o644}
	extra := Item{path = "bin/extra", type = .Regular, mode = 0o755, data = p[0].data}
	link := Item{path = "bin/noko-storage", type = .Symlink, mode = 0o755, target = "noko"}
	loose := Item{path = "bin/noko-storage", type = .Regular, mode = 0o777, data = p[1].data}
	other_dir := Item{path = "lib", type = .Directory, mode = 0o755}

	// The control: the exact list is accepted.
	good := raw_archive(t, {dir, noko, storage}, .Deflate, a)
	_, good_err := read_archive(u, .Darwin_Arm64, good, a)
	testing.expect_value(t, good_err, Error.None)

	for items, i in ([][]Item{
		{dir, noko},
		{dir, noko, storage, extra},
		{dir, noko, storage, storage},
		{dir, storage, noko},
		{dir, noko, link},
		{dir, noko, loose},
		{dir, noko, storage, licence},
		{noko, storage},
		{other_dir, noko, storage},
		{dir, noko, extra},
		{},
	}) {
		data := raw_archive(t, items, .Deflate, a)
		_, err := read_archive(u, .Darwin_Arm64, data, a)
		testing.expectf(t, err == .Archive_Member, "list %d: got %v", i, err)
	}

	plain := raw_archive(t, {dir, noko, storage}, .Store, a)
	_, plain_err := read_archive(u, .Darwin_Arm64, plain, a)
	testing.expect_value(t, plain_err, Error.Archive_Format)
}

@(test)
archive_truncated :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	c := shipped(t, a)
	u := &c.units[0]
	// 64 KiB that do not compress make the last member most of the archive.
	data, err := write_archive(u, .Darwin_Arm64, programs(a, 64 * 1024), a)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, len(data) > 48 * 1024, "the last member compressed away")
	if len(data) <= 48 * 1024 {
		return
	}
	for cut, i in ([]int{len(data) - 16 * 1024, len(data) - 8, len(data) - 1}) {
		_, cut_err := read_archive(u, .Darwin_Arm64, data[:cut], a)
		testing.expectf(t, cut_err == .Archive_Format, "cut %d: got %v", i, cut_err)
	}
}

@(test)
checksum_file :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	ABC :: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
	abc := transmute([]u8)string("abc")
	line, err := checksum_text(abc, "x.tar.gz", a)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, line, ABC + "  x.tar.gz\n")
	digest, check_err := check_checksum(line, "x.tar.gz", abc)
	testing.expect_value(t, check_err, Error.None)
	testing.expect_value(t, digest, ABC)

	upper := strings.to_upper(ABC, a) or_else ""
	for text in ([]string{
		ABC + "  y.tar.gz\n",
		strings.concatenate({upper, "  x.tar.gz\n"}, a) or_else "",
		ABC + "  x.tar.gz",
		ABC + " *x.tar.gz\n",
		ABC + "  x.tar.gz\n\n",
		"",
	}) {
		_, format_err := check_checksum(text, "x.tar.gz", abc)
		testing.expectf(t, format_err == .Checksum_Format, "%q: got %v", text, format_err)
	}
	_, changed := check_checksum(line, "x.tar.gz", transmute([]u8)string("abd"))
	testing.expect_value(t, changed, Error.Checksum_Mismatch)
}

STABLE_TEXT :: `class Noko < Formula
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
`

PINNED_TEXT :: `class NokoAT010 < Formula
  desc "Workflow orchestration and plugin runtime CLI"
  homepage "https://github.com/tacogips/noko"
  license "MIT"
  keg_only :versioned_formula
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
`

TWO_TARGETS_TEXT :: `class Noko < Formula
  desc "Workflow orchestration and plugin runtime CLI"
  homepage "https://github.com/tacogips/noko"
  license "MIT"
  depends_on macos: :big_sur
  on_macos do
    on_arm do
      url "https://github.com/tacogips/noko/releases/download/v0.1.0/noko-0.1.0-darwin-arm64.tar.gz"
      sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    end
    on_intel do
      url "https://github.com/tacogips/noko/releases/download/v0.1.0/noko-0.1.0-darwin-x64.tar.gz"
      sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    end
  end
  def install
    bin.install "noko", "noko-storage"
  end
  test do
    assert_equal "noko #{version} (odin)\n", shell_output("#{bin}/noko --version")
  end
end
`

A64 :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
B64 :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

@(test)
formula_text :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	c := shipped(t, a)
	arm := Pin{target = .Darwin_Arm64, sha256 = A64, min_os = {11, 0}}
	intel := Pin{target = .Darwin_X64, sha256 = B64, min_os = {11, 0}}

	stable, stable_err := render_formula(&c, "noko", "0.1.0", {arm}, false, a)
	testing.expect_value(t, stable_err, Error.None)
	testing.expect_value(t, stable, STABLE_TEXT)
	pinned, pinned_err := render_formula(&c, "noko", "0.1.0", {arm}, true, a)
	testing.expect_value(t, pinned_err, Error.None)
	testing.expect_value(t, pinned, PINNED_TEXT)

	Version :: struct {
		v:    Os_Version,
		line: string, // "" means refused
	}
	for row in ([]Version{
		{{10, 15}, "  depends_on macos: :big_sur\n"},
		{{11, 0}, "  depends_on macos: :big_sur\n"},
		{{14, 2}, "  depends_on macos: :sequoia\n"},
		{{26, 0}, "  depends_on macos: :tahoe\n"},
		{{26, 1}, ""},
		{{27, 0}, ""},
	}) {
		pin := arm
		pin.min_os = row.v
		text, err := render_formula(&c, "noko", "0.1.0", {pin}, false, a)
		if row.line == "" {
			testing.expectf(t, err == .Image_System, "%v: got %v", row.v, err)
		} else {
			testing.expectf(t, err == .None && strings.contains(text, row.line), "%v: got %v %q", row.v, err, text)
		}
	}

	_, no_pin := render_formula(&c, "noko", "0.1.0", {}, false, a)
	testing.expect_value(t, no_pin, Error.Unsupported_Target)
	_, extra := render_formula(&c, "noko", "0.1.0", {arm, intel}, false, a)
	testing.expect_value(t, extra, Error.Unsupported_Target)
	_, repeated := render_formula(&c, "noko", "0.1.0", {arm, arm}, false, a)
	testing.expect_value(t, repeated, Error.Unsupported_Target)
	upper := arm
	upper.sha256 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	_, checksum := render_formula(&c, "noko", "0.1.0", {upper}, false, a)
	testing.expect_value(t, checksum, Error.Checksum_Format)
	_, version := render_formula(&c, "noko", "v0.1.0", {arm}, false, a)
	testing.expect_value(t, version, Error.Bad_Version)

	c.units[0].targets = {.Darwin_Arm64, .Darwin_X64}
	two, two_err := render_formula(&c, "noko", "0.1.0", {intel, arm}, false, a)
	testing.expect_value(t, two_err, Error.None)
	testing.expect_value(t, two, TWO_TARGETS_TEXT)
}

@(test)
formula_escapes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	c := shipped(t, a)
	c.units[0].description = `a"b#{c}\d`
	c.units[0].version_line = `n"#x {version}`
	arm := Pin{target = .Darwin_Arm64, sha256 = A64, min_os = {11, 0}}
	text, err := render_formula(&c, "noko", "0.1.0", {arm}, false, a)
	testing.expect_value(t, err, Error.None)
	testing.expectf(t, strings.contains(text, "  desc \"a\\\"b\\#{c}\\\\d\"\n"), "description: %q", text)
	testing.expectf(t, strings.contains(text, "    assert_equal \"n\\\"\\#x #{version}\\n\", "), "test line: %q", text)
}

@(private = "file")
Image_Cut :: enum {Before, After, Force, Unexpected}

@(private = "file")
Image_Trace :: struct {
	cuts: [96]Image_Cut,
	calls, deny: int,
	unexpected: bool,
}

@(private = "file")
trace_image :: proc(data: rawptr, units: u64, force: bool) -> bool {
	trace := cast(^Image_Trace)data
	cut: Image_Cut = .Unexpected
	if units == 1 && !force do cut = .Before
	if units == 0 do cut = force ? .Force : .After
	if trace.calls < len(trace.cuts) do trace.cuts[trace.calls] = cut
	trace.unexpected ||= cut == .Unexpected
	trace.calls += 1
	return trace.deny == 0 || trace.calls < trace.deny
}

@(private = "file")
inspect_image_differential :: proc(t: ^testing.T, bytes: []u8, target: Target,
	trace: ^Image_Trace = nil) -> (Os_Version, Error) {
	local: Image_Trace
	record := trace == nil ? &local : trace
	want_version, want_err := inspect_image(bytes, target)
	version, err, state := inspect_image_checked(bytes, target, record, trace_image)
	testing.expect_value(t, state, Inspection_State.Completed)
	testing.expect_value(t, version, want_version)
	testing.expect_value(t, err, want_err)
	testing.expect(t, !record.unexpected)
	return version, err
}

@(private = "file")
expect_image_veto :: proc(t: ^testing.T, bytes: []u8, deny: int) {
	trace := Image_Trace{deny = deny}
	version, err, state := inspect_image_checked(bytes, .Darwin_Arm64, &trace, trace_image)
	testing.expect_value(t, state, Inspection_State.Vetoed)
	testing.expect_value(t, version, Os_Version{})
	testing.expect_value(t, err, Error.Image_Format)
	testing.expect_value(t, trace.calls, deny)
}

@(private = "file")
expect_image_refusal :: proc(t: ^testing.T, bytes: []u8, want: Error, calls: int) {
	trace := Image_Trace{deny = calls + 1}
	version, err := inspect_image_differential(t, bytes, .Darwin_Arm64, &trace)
	testing.expect_value(t, version, Os_Version{})
	testing.expect_value(t, err, want)
	testing.expect_value(t, trace.calls, calls)
	expect_image_veto(t, bytes, calls)
}

@(test)
checked_image_arguments_and_veto :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	bytes := build_image(good_spec(), virtual.arena_allocator(&arena))
	trace: Image_Trace
	for args in ([3]struct{data: rawptr, proceed: proc(rawptr, u64, bool) -> bool}{
		{nil, nil}, {nil, trace_image}, {&trace, nil},
	}) {
		version, err, state := inspect_image_checked(bytes, .Darwin_Arm64, args.data, args.proceed)
		testing.expect_value(t, state, Inspection_State.Invalid_Argument)
		testing.expect_value(t, version, Os_Version{})
		testing.expect_value(t, err, Error.Image_Format)
	}
	testing.expect_value(t, trace.calls, 0)

	// Exercise every reachable callback on a successful scan, a late refusal
	// after a version has been decoded, and a short header.
	for sample in ([][]u8{bytes, bytes[:len(bytes) - 1], bytes[:31]}) {
		trace = {}
		inspect_image_differential(t, sample, .Darwin_Arm64, &trace)
		for deny in 1 ..= trace.calls {
			expect_image_veto(t, sample, deny)
		}
	}
}

@(test)
checked_image_local_refusal_precedes_later_veto :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	spec := good_spec()
	spec.libraries = {}
	bytes := build_image(spec, a)
	expect_image_refusal(t, bytes[:31], .Image_Format, 1)
	expect_image_refusal(t, bytes[:len(bytes) - 1], .Image_Unsigned, 5)
	// The successful control still samples both the final command return
	// and the inspection return.
	expect_image_veto(t, bytes, 6)
	expect_image_veto(t, bytes, 7)
	for patch in ([]struct{at: int, value: u32, want: Error, calls: int}{
		{4, 0x0100_0007, .Image_Target, 1},
		{36, 4, .Image_Format, 3},
		{40, 2, .Image_System, 3},
		{16, 1, .Image_Format, 3}, // Unconsumed command bytes take precedence over signature count.
		{56, 0x19, .Image_Unsigned, 5}, // The last command is opaque, leaving no signature.
		{32, 0x19, .Image_System, 5}, // The first command is opaque, leaving no build version.
	}) {
		patched := build_image(spec, a)
		put_u32(patched, patch.at, patch.value)
		expect_image_refusal(t, patched, patch.want, patch.calls)
	}
	spec.libraries = {"@rpath/lib.dylib"}
	expect_library_trace(t, build_image(spec, a), .Image_Library, 1, 0)
	spec.libraries = {"/usr/lib/.."}
	expect_library_trace(t, build_image(spec, a), .Image_Library, 1, 1)
}

@(test)
checked_image_command_and_size_limits :: proc(t: ^testing.T) {
	// Only the first page is needed. The oversized variant must refuse
	// before parsing, and the others read only the small command region.
	bytes, reserve_err := virtual.reserve(512 * 1024 * 1024 + 1)
	if !testing.expect_value(t, reserve_err, mem.Allocator_Error.None) do return
	defer virtual.release(raw_data(bytes), uint(len(bytes)))
	// Commit enough for the largest command list below.
	if !testing.expect_value(t, virtual.commit(raw_data(bytes), 64 * 1024), mem.Allocator_Error.None) do return

	put_u32(bytes, 0, 0xfeed_facf)
	put_u32(bytes, 4, 0x0100_000c)
	put_u32(bytes, 12, 2)
	put_u32(bytes, 32, 0x32)
	put_u32(bytes, 36, 24)
	put_u32(bytes, 40, 1)
	put_u32(bytes, 44, 0x000e_0200)
	for count in ([3]int{4097, 4095, 4096}) {
		at := 56
		for _ in 0 ..< count - 2 {
			put_u32(bytes, at, 0x19)
			put_u32(bytes, at + 4, 8)
			at += 8
		}
		put_u32(bytes, at, 0x1d)
		put_u32(bytes, at + 4, 16)
		put_u32(bytes, at + 8, u32(at + 16))
		put_u32(bytes, at + 12, 1)
		put_u32(bytes, 16, u32(count))
		put_u32(bytes, 20, u32(at + 16 - 32))
		if count > 4096 {
			expect_image_refusal(t, bytes[:at + 17], .Image_Format, 1)
			continue
		}
		trace: Image_Trace
		version, err := inspect_image_differential(t, bytes[:at + 17], .Darwin_Arm64, &trace)
		testing.expect_value(t, version, Os_Version{14, 2})
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, trace.calls, 2 * count + 3)
		for deny in ([4]int{3, 4097, 2 * count + 1, 2 * count + 3}) {
			expect_image_veto(t, bytes[:at + 17], deny)
		}
	}
	for delta in -1 ..= 0 {
		_, err := inspect_image_differential(t, bytes[:512 * 1024 * 1024 + delta], .Darwin_Arm64)
		testing.expect_value(t, err, Error.None)
	}
	expect_image_refusal(t, bytes, .Too_Large, 1)
}

@(private = "file")
expect_library_trace :: proc(t: ^testing.T, bytes: []u8, want: Error, nul_blocks, component_blocks: int,
	nul_force := 0, component_force := 0) {
	trace: Image_Trace
	nul_refused := want == .Image_Format
	component_refused := want == .Image_Library && component_blocks > 0
	if want != .None {
		// An invalid prefix is refused before the first component block.
		calls := 5 + 2 * (nul_blocks + component_blocks) - int(nul_refused || component_refused)
		trace.deny = calls + 1
	}
	version, err := inspect_image_differential(t, bytes, .Darwin_Arm64, &trace)
	testing.expect_value(t, err, want)
	// Header, build command, then the beginning of the library command.
	for cut, i in ([5]Image_Cut{.Before, .After, .Before, .After, .Before}) {
		testing.expect_value(t, trace.cuts[i], cut)
	}
	cursor := 5
	for pass in ([2]struct{blocks, force: int, refused: bool}{
		{nul_blocks, nul_force, nul_refused},
		{component_blocks, component_force, component_refused},
	}) {
		for block in 1 ..= pass.blocks {
			testing.expect_value(t, trace.cuts[cursor], Image_Cut.Before)
			cursor += 1
			if pass.refused && block == pass.blocks {
				expect_image_veto(t, bytes, cursor)
				break
			}
			testing.expect_value(t, trace.cuts[cursor], block == pass.force ? Image_Cut.Force : Image_Cut.After)
			if block == 1 || block == pass.blocks / 2 || block == pass.blocks || block == pass.force {
				expect_image_veto(t, bytes, cursor)
				expect_image_veto(t, bytes, cursor + 1)
			}
			cursor += 1
		}
	}
	if want == .None {
		for cut, i in ([4]Image_Cut{.After, .Before, .After, .After}) {
			testing.expect_value(t, trace.cuts[cursor + i], cut)
		}
		cursor += 4
	} else {
		testing.expect_value(t, version, Os_Version{})
	}
	testing.expect_value(t, trace.calls, cursor)
}

@(test)
checked_image_large_library_and_padding :: proc(t: ^testing.T) {
	MIB :: 1024 * 1024
	NAME :: 56 + 24
	BODY_END :: NAME + 16 * MIB + 8
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	bytes, alloc_err := make([]u8, BODY_END + 32, a)
	if !testing.expect_value(t, alloc_err, mem.Allocator_Error.None) do return
	spec := good_spec()
	spec.libraries = {}
	small := build_image(spec, a)
	copy(bytes[:56], small[:56])
	copy(bytes[BODY_END:], small[56:])
	put_u32(bytes, 16, 3)
	put_u32(bytes, 20, BODY_END + 16 - 32)
	put_u32(bytes, BODY_END + 8, BODY_END + 16)
	put_u32(bytes, 56, 0xc)
	put_u32(bytes, 60, BODY_END - 56)
	put_u32(bytes, 64, 24)

	name := bytes[NAME:BODY_END]
	for i in 0 ..< len(name) do name[i] = 'a'
	copy(name, "/usr/lib/")
	expect_library_trace(t, bytes, .Image_Format, 17, 0, 16)
	// End the NUL-less name exactly at the forced poll boundary.
	put_u32(bytes, 60, BODY_END - 56 - 8)
	expect_library_trace(t, bytes, .Image_Format, 16, 0)
	put_u32(bytes, 60, BODY_END - 56)
	for boundary in ([2]int{MIB, 16 * MIB}) {
		for delta in -1 ..= 1 {
			length := boundary + delta
			name[length] = 0
			nul_force := length + 1 >= 16 * MIB ? 16 : 0
			component_force := length >= 16 * MIB ? 16 : 0
			expect_library_trace(t, bytes, .None, length / MIB + 1, (length + MIB - 1) / MIB,
				nul_force, component_force)
			name[length] = 'a'
		}
	}
	// Recognize a parent component split across two byte blocks.
	copy(name[MIB - 2:], "/..\x00")
	expect_library_trace(t, bytes, .Image_Library, 2, 2)
	copy(name[MIB - 2:], "aaaa")
	// A parent component ending at the forced poll boundary is a refusal
	// whether it ends at the NUL or at a slash.
	copy(name[16 * MIB - 3:], "/..\x00")
	expect_library_trace(t, bytes, .Image_Library, 17, 16, 16)
	copy(name[16 * MIB - 4:], "/../\x00")
	expect_library_trace(t, bytes, .Image_Library, 17, 16, 16)
	// A short name ignores arbitrary padding, even in a large command.
	copy(name, "/usr/lib/\xff//./x\\\x00")
	expect_library_trace(t, bytes, .None, 1, 1)
	// An unknown command skips the entire payload.
	put_u32(bytes, 56, 0x19)
	trace: Image_Trace
	_, err := inspect_image_differential(t, bytes, .Darwin_Arm64, &trace)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, trace.calls, 9)
}

@(test)
checked_image_component_limit :: proc(t: ^testing.T) {
	PREFIX :: "/usr/lib/"
	PARENT :: ".."
	LAST_COUNT :: 257
	FIXED_COMPONENTS :: 4 // Three delimiters in PREFIX and one final component.
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	for count in 255 ..= LAST_COUNT {
		name: [len(PREFIX) + LAST_COUNT - FIXED_COMPONENTS + len(PARENT)]u8
		copy(name[:], PREFIX)
		tail_start := len(PREFIX) + count - FIXED_COMPONENTS
		for i in len(PREFIX) ..< tail_start do name[i] = '/'
		tail := name[tail_start:tail_start + len(PARENT)]
		copy(tail, PARENT)
		spec := good_spec()
		spec.libraries = {string(name[:tail_start + len(tail)])}
		blocks := count <= 256 ? 1 : 2
		expect_library_trace(t, build_image(spec, a), .Image_Library, 1, blocks)
		tail[1] = 'x'
		expect_library_trace(t, build_image(spec, a), .None, 1, blocks)
	}
}
