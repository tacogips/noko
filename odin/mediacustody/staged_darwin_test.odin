#+test
#+build darwin
package mediacustody

import "core:os"
import px "core:sys/posix"
import "core:testing"

@(test)
staging_survives_source_removal_and_detects_content_substitution :: proc(t: ^testing.T) {
	path, err := os.make_directory_temp("", "noko-media-custody-", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(path)
	defer os.remove_all(path)
	cpath, cerr := strings_clone(path)
	if !testing.expect(t, cerr) {return}
	defer delete(cpath)
	host := px.open(cstring(raw_data(cpath)), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, host >= 0) {return}
	defer px.close(host)
	if !testing.expect(t, px.fchmod(host, px.S_IRWXU) == .OK) {return}
	if !testing.expect(t, px.mkdirat(host, "original", px.S_IRWXU) == .OK) {return}
	inputs := px.openat(host, "original", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, inputs >= 0) {return}
	defer px.close(inputs)
	data := transmute([]u8)string("test input")
	input := Input{node = "speech", role = .Audio, size = u32(len(data)), digest = digest(data)}
	leaves := [1]Input_Leaf{{input, "sample"}}
	fd := create_file(inputs, "sample")
	if !testing.expect(t, fd >= 0) {return}
	testing.expect(t, write_all(fd, data))
	testing.expect_value(t, close(fd, .Ok), Status.Ok)
	testing.expect_value(t, preflight(inputs, leaves[:]), Status.Ok)

	info, valid := private_directory(host)
	if !testing.expect(t, valid) {return}
	scope := EXAMPLE_SCOPE
	scope.device, scope.inode = media_device(info.st_dev), u64(info.st_ino)
	before, staged := stage(host, inputs, scope, leaves[:])
	if !testing.expect_value(t, staged, Status.Ok) {return}
	testing.expect(t, px.unlinkat(inputs, "sample", {}) == .OK)
	bytes: [MAX_MANIFEST_SIZE]u8
	m, after, reopened := verify(host, scope.device, bytes[:])
	if !testing.expect(t, reopened == .Ok && before == after && m.scope == scope) {return}
	snapshot, read := input_bytes(host, scope.device, &m, 0, context.allocator)
	defer delete(snapshot)
	testing.expect(t, read == .Ok && string(snapshot) == string(data))

	dir, _, opened := open_inputs(host, scope.device)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer px.close(dir)
	changed := px.openat(dir, "000", {.WRONLY, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, changed >= 0) {return}
	testing.expect(t, write_all(changed, transmute([]u8)string("swap input")))
	testing.expect_value(t, close(changed, .Ok), Status.Ok)
	_, _, mismatch := verify(host, scope.device, bytes[:])
	testing.expect_value(t, mismatch, Status.Changed)
	testing.expect(t, string(snapshot) == "test input")
}

@(private)
strings_clone :: proc(s: string) -> ([]u8, bool) {
	out, err := make([]u8, len(s) + 1)
	if err != nil {return nil, false}
	copy(out, s)
	return out, true
}

@(test)
source_replacement_rolls_back_owned_staging :: proc(t: ^testing.T) {
	path, err := os.make_directory_temp("", "noko-media-changed-", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(path)
	defer os.remove_all(path)
	cpath, cloned := strings_clone(path)
	if !testing.expect(t, cloned) {return}
	defer delete(cpath)
	host := px.open(cstring(raw_data(cpath)), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, host >= 0) {return}
	defer px.close(host)
	if !testing.expect(t, px.fchmod(host, px.S_IRWXU) == .OK) {return}
	if !testing.expect(t, px.mkdirat(host, "original", px.S_IRWXU) == .OK) {return}
	inputs := px.openat(host, "original", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, inputs >= 0) {return}
	defer px.close(inputs)
	row := Input_Leaf{{node = "speech", role = .Audio, size = 4,
	                  digest = digest(transmute([]u8)string("good"))}, "sample"}
	fd := create_file(inputs, "sample")
	if !testing.expect(t, fd >= 0) {return}
	testing.expect(t, write_all(fd, transmute([]u8)string("swap")))
	testing.expect_value(t, close(fd, .Ok), Status.Ok)
	info, valid := private_directory(host)
	if !testing.expect(t, valid) {return}
	scope := EXAMPLE_SCOPE
	scope.device, scope.inode = media_device(info.st_dev), u64(info.st_ino)
	_, staged := stage(host, inputs, scope, {row})
	testing.expect_value(t, staged, Status.Changed)
	found: px.stat_t
	testing.expect(t, px.fstatat(host, STAGE, &found, {.SYMLINK_NOFOLLOW}) != .OK && px.errno() == .ENOENT)
	testing.expect(t, px.fstatat(host, INPUTS, &found, {.SYMLINK_NOFOLLOW}) != .OK && px.errno() == .ENOENT)
	testing.expect(t, px.fstatat(inputs, "sample", &found, {.SYMLINK_NOFOLLOW}) == .OK)
}

@(test)
darwin_device_identity_keeps_high_bit_without_sign_extension :: proc(t: ^testing.T) {
	for raw in ([4]u32{0x00000001, 0x7fffffff, 0x80000000, 0xffffffff}) {
		device := transmute(px.dev_t)raw
		testing.expect_value(t, media_device(device), u64(raw))
	}
}
