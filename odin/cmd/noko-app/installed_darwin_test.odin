#+test
#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:testing"
import px "core:sys/posix"
import dd "../../desktopdelivery"

// These imports are used only by the opt-in test bodies.
@(private = "file")
managed_install_test_imports :: proc() {
	_ = fmt.ctprintf
	_ = mem.nil_allocator
	_ = testing.fail
	_ = dd.digest_bytes
}

when #config(NOKO_MANAGED_LAUNCH_TESTS, false) {
	@(test)
	managed_install_reads_only_the_exact_bounded_stage_sidecar :: proc(t: ^testing.T) {
		path, made := private_home(t)
		if !made do return
		directory := fmt.ctprintf("%s", path)
		defer testing.expect(t, px.rmdir(directory) == .OK)
		fd := px.open(directory, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, fd >= 0) do return
		defer testing.expect(t, px.close(fd) == .OK)
		st: px.stat_t
		if !testing.expect(t, px.fstat(fd, &st) == .OK) do return
		device := generation_stat_id(st).device
		stage :: "stage-01000000000000000000000000000000"
		if !testing.expect(t, px.mkdirat(fd, stage, {.IRUSR, .IWUSR, .IXUSR}) == .OK) do return
		defer testing.expect(t, px.unlinkat(fd, stage, {.REMOVEDIR}) == .OK)
		box := px.openat(fd, stage, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, box >= 0) do return
		defer testing.expect(t, px.close(box) == .OK)
		data := transmute([]u8)string("approved bundle record")
		manifest := managed_install_test_file(box, "bundle.record", 0o600, data)
		if !testing.expect(t, manifest >= 0) do return
		defer testing.expect(t, px.unlinkat(box, "bundle.record", {}) == .OK)
		defer testing.expect(t, px.close(manifest) == .OK)

		pin := dd.Bundle_Pin{{0 = 1}, dd.digest_bytes(data)}
		bytes, read := installed_manifest(fd, device, pin, context.allocator)
		testing.expect_value(t, read, dd.Error.None)
		testing.expect_value(t, string(bytes), string(data))
		delete(bytes)
		no_memory, refused := installed_manifest(fd, device, pin, mem.nil_allocator())
		testing.expect_value(t, refused, dd.Error.Allocation)
		testing.expect(t, no_memory == nil)
		bad := pin
		bad.digest[0] ~= 1
		bad_bytes, wrong := installed_manifest(fd, device, bad, context.allocator)
		testing.expect_value(t, wrong, dd.Error.Pin)
		delete(bad_bytes)
		if !testing.expect(t, px.ftruncate(manifest, px.off_t(dd.MAX_RECORD_BYTES+1)) == .OK) do return
		big_bytes, large := installed_manifest(fd, device, pin, context.allocator)
		testing.expect_value(t, large, dd.Error.Bounds)
		delete(big_bytes)
		if !testing.expect(t, px.fchmod(manifest, transmute(px.mode_t)u16(0o644)) == .OK) do return
		unsafe_bytes, unsafe_mode := installed_manifest(fd, device, pin, context.allocator)
		testing.expect_value(t, unsafe_mode, dd.Error.Identity)
		delete(unsafe_bytes)
	}

	@(test)
	managed_install_detects_same_bytes_replacement_and_missing_lease :: proc(t: ^testing.T) {
		path, made := private_home(t)
		if !made do return
		directory := fmt.ctprintf("%s", path)
		defer testing.expect(t, px.rmdir(directory) == .OK)
		fd := px.open(directory, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, fd >= 0) do return
		defer testing.expect(t, px.close(fd) == .OK)
		testing.expect(t, !generation_lease(fd))
		if !testing.expect(t, generation_flock(i32(fd), 2 | 4) == 0) do return
		testing.expect(t, generation_lease(fd))

		data := transmute([]u8)string("same offline image")
		first := managed_install_test_file(fd, "noko-app", 0o755, data)
		if !testing.expect(t, first >= 0) do return
		defer testing.expect(t, px.close(first) == .OK)
		defer testing.expect(t, px.unlinkat(fd, "noko-app", {}) == .OK)
		second := managed_install_test_file(fd, "other", 0o755, data)
		if !testing.expect(t, second >= 0) do return
		defer testing.expect(t, px.close(second) == .OK)
		other_named := true
		defer if other_named do testing.expect(t, px.unlinkat(fd, "other", {}) == .OK)
		st: px.stat_t
		if !testing.expect(t, px.fstat(fd, &st) == .OK) do return
		device := generation_stat_id(st).device
		pinned, original, err := generation_open_node(fd, "noko-app", 0o100755, device)
		if !testing.expect(t, err == .None && pinned >= 0) do return
		defer testing.expect(t, px.close(pinned) == .OK)
		if !testing.expect(t, px.renameat(fd, "other", fd, "noko-app") == .OK) do return
		other_named = false
		_, _, matches := generation_sample(fd, pinned, "noko-app", 0o100755, device, true)
		testing.expect(t, !matches)
		if !testing.expect(t, px.fstat(pinned, &st) == .OK) do return
		testing.expect_value(t, generation_stat_id(st), original.id)
		testing.expect(t, generation_lease(fd))
	}
}

@(private = "file")
managed_install_test_file :: proc(dir: px.FD, leaf: cstring, mode: u16, data: []u8) -> px.FD {
	fd := px.openat(dir, leaf, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC}, transmute(px.mode_t)mode)
	if fd < 0 do return -1
	if px.fchmod(fd, transmute(px.mode_t)mode) == .OK && managed_launch_test_write(fd, data) do return fd
	_ = px.close(fd)
	_ = px.unlinkat(dir, leaf, {})
	return -1
}
