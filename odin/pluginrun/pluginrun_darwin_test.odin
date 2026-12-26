#+test
#+build darwin
package pluginrun

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
temp_folder :: proc(t: ^testing.T) -> string {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template := make([]u8, 1024, context.temp_allocator)
	copy(template, strings.concatenate({base, "/pluginrun.XXXXXXXX"}, context.temp_allocator))
	testing.expect(t, posix.mkdtemp(raw_data(template)) != nil)
	return string(cstring(raw_data(template)))
}

@(private = "file")
spelled :: proc(parts: ..string) -> cstring {
	return strings.clone_to_cstring(strings.concatenate(parts, context.temp_allocator), context.temp_allocator)
}

@(private = "file")
digest_of :: proc(data: string) -> (sum: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)data)
	sha2.final(&ctx, sum[:])
	return
}

@(private = "file")
write_file :: proc(t: ^testing.T, path: cstring, data: string, mode: u16) {
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, mode_bits(mode))
	if !testing.expect(t, fd >= 0) {return}
	testing.expect(t, posix.fchmod(fd, mode_bits(mode)) == .OK && write_all(fd, transmute([]u8)data))
	testing.expect(t, posix.close(fd) == .OK)
}

@(private = "file")
exists :: proc(path: cstring) -> bool {
	st: posix.stat_t
	return posix.lstat(path, &st) == .OK
}

@(test)
a_changed_program_is_not_started :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := temp_folder(t)
	PROGRAM :: "#!/bin/sh\nexit 0\n"
	source, link, plain := spelled(root, "/source"), spelled(root, "/link"), spelled(root, "/plain")
	write_file(t, source, PROGRAM, 0o700)
	write_file(t, plain, PROGRAM, 0o600)
	testing.expect(t, posix.symlink(source, link) == .OK)
	dir := posix.open(spelled(root), {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, dir >= 0) {return}
	defer posix.close(dir)
	copied := spelled(root, "/copy")
	digest := digest_of(PROGRAM)

	other := digest
	other[31] ~= 1
	testing.expect(t, !pin_program(dir, source, "copy", other, context.allocator))
	testing.expect(t, !pin_program(dir, link, "copy", digest, context.allocator))
	testing.expect(t, !pin_program(dir, plain, "copy", digest, context.allocator))
	testing.expect(t, !exists(copied))
	// The control: the same file under its own digest is copied, read only.
	testing.expect(t, pin_program(dir, source, "copy", digest, context.allocator))
	st: posix.stat_t
	testing.expect(t, posix.lstat(copied, &st) == .OK && u32(transmute(posix._mode_t)st.st_mode) & 0o777 == 0o500)

	for path in ([?]cstring{copied, link, plain, source}) {_ = posix.unlink(path)}
	_ = posix.rmdir(spelled(root))
}

@(private = "file")
Failing :: struct {
	backing:        mem.Allocator,
	requests, fail: int, // fail: the request that returns an error; 0 none
	live:           int,
}

@(private = "file")
failing_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		f.requests += 1
		if f.requests == f.fail {return nil, .Out_Of_Memory}
	}
	out, err := f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if err == nil {f.live += 1}
	case .Free:
		if err == nil && old != nil {f.live -= 1}
	}
	return out, err
}

@(test)
a_failed_allocation_starts_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := temp_folder(t)
	marker, guard := spelled(root, "/started"), spelled(root, "/guard")
	// A stand-in guard that only records that it was started.
	script := strings.concatenate({"#!/bin/sh\n: > '", root, "/started'\n"}, context.temp_allocator)
	write_file(t, guard, script, 0o700)
	r := Request{home = "/h", program = "/p", working_dir = "/d", timeout_ms = 1000}

	for fail in 1 ..= 2 {
		f := Failing{backing = context.allocator, fail = fail}
		output, _, status := run(string(guard), r, nil, nil, {failing_proc, &f})
		testing.expect_value(t, status, Status.Not_Started)
		testing.expect(t, output == nil && f.requests == fail && f.live == 0)
		testing.expect(t, !exists(marker))
	}
	// The control: with memory the guard is started. It greets nobody.
	f := Failing{backing = context.allocator}
	output, _, status := run(string(guard), r, nil, nil, {failing_proc, &f})
	testing.expect(t, status != .Ended && output == nil && f.live == 0)
	testing.expect(t, exists(marker))

	_ = posix.unlink(marker)
	_ = posix.unlink(guard)
	_ = posix.rmdir(spelled(root))
}
