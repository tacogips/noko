#+test
#+build darwin
package runhome

import approot "../approot"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
temp :: proc(path: string) -> cstring {return strings.clone_to_cstring(path, context.temp_allocator)}

@(private = "file")
join :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}

@(private = "file")
mode_bits :: proc(mode: u16) -> posix.mode_t {return transmute(posix.mode_t)mode}

// A private canonical HOME below TMPDIR.
@(private = "file")
fixture :: proc(t: ^testing.T, label: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" {base = "."}
	resolved: [4096]u8
	real := posix.realpath(temp(base), raw_data(resolved[:]))
	testing.expect(t, real != nil)
	dir := fmt.aprintf("%s/runhome-%s-%d", string(real), label, posix.getpid(), allocator = context.temp_allocator)
	testing.expect(t, posix.mkdir(temp(dir), mode_bits(0o700)) == .OK)
	return dir
}

@(private = "file")
erase :: proc(path: string) {
	st: posix.stat_t
	if posix.lstat(temp(path), &st) != .OK {return}
	if posix.S_ISDIR(st.st_mode) {
		posix.chmod(temp(path), mode_bits(0o700))
		if handle := posix.opendir(temp(path)); handle != nil {
			names: [dynamic]string
			names.allocator = context.temp_allocator
			for {
				item := posix.readdir(handle)
				if item == nil {break}
				name := string(cstring(raw_data(item.d_name[:])))
				if name != "." && name != ".." {append(&names, strings.clone(name, context.temp_allocator))}
			}
			posix.closedir(handle)
			for name in names {erase(join(path, "/", name))}
		}
		posix.rmdir(temp(path))
	} else {
		posix.unlink(temp(path))
	}
}

@(private = "file")
mode_of :: proc(path: string) -> u32 {
	st: posix.stat_t
	if posix.lstat(temp(path), &st) != .OK {return 0}
	return u32(transmute(posix._mode_t)st.st_mode)
}

@(private = "file")
write_file :: proc(t: ^testing.T, path: string, mode: u16) {
	fd := posix.open(temp(path), {.CREAT, .WRONLY, .EXCL}, {.IRUSR, .IWUSR})
	testing.expect(t, fd >= 0, path)
	posix.fchmod(fd, mode_bits(mode))
	posix.close(fd)
}

// A heap that knows the size of what it gave out. A release or a growth that
// states another size is counted, and request number fail_at is refused.
@(private = "file")
Sized :: struct {
	ptr:             [16]rawptr,
	size:            [16]int,
	asked, fail_at:  int,
	live, wrong:     int,
	backing:         mem.Allocator,
}

@(private = "file")
sized :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	s := (^Sized)(data)
	at := -1
	for p, i in s.ptr {
		if old_memory != nil && p == old_memory {at = i}
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.asked += 1
		if s.asked == s.fail_at {return nil, .Out_Of_Memory}
		if old_memory != nil && (at < 0 || s.size[at] != old_size) {s.wrong += 1}
	case .Free:
		if old_memory == nil {break}
		if at < 0 || s.size[at] != old_size {s.wrong += 1}
		if at >= 0 {
			s.ptr[at] = nil
			s.live -= 1
		}
	}
	out, err := s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil || mode == .Free || len(out) == 0 {return out, err}
	if at < 0 {
		for p, i in s.ptr {
			if p == nil {
				at = i
				s.live += 1
				break
			}
		}
	}
	if at < 0 {
		s.wrong += 1
		return out, err
	}
	s.ptr[at], s.size[at] = raw_data(out), size
	return out, err
}

// numbers gives storage of exactly its length, whatever was grown on the way,
// and keeps nothing when any request is refused.
@(private = "file")
exact_lists :: proc(t: ^testing.T) {
	for count in ([?]int{0, 1, 3, 33}) {
		home := fixture(t, "exact")
		defer erase(home)
		for i in 0 ..< count {
			n, failure := reserve(home)
			if !testing.expect(t, failure.reason == .None && n == u64(i + 1)) {return}
		}
		for fail_at := 1; fail_at <= 32; fail_at += 1 {
			s := Sized{fail_at = fail_at, backing = context.allocator}
			a := mem.Allocator{sized, &s}
			list, failure := numbers(home, a)
			if s.asked >= fail_at {
				testing.expectf(t, failure.reason == .IO && list == nil, "%d names, request %d: %v", count, fail_at, failure.reason)
				testing.expectf(t, s.live == 0 && s.wrong == 0, "%d names, request %d: live %d wrong %d", count, fail_at, s.live, s.wrong)
				continue
			}
			testing.expect_value(t, failure.reason, Reason.None)
			testing.expect_value(t, len(list), count)
			for v, i in list {testing.expect_value(t, v, u64(count - i))}
			testing.expectf(t, s.live == min(count, 1), "%d names: %d blocks held", count, s.live)
			delete(list, a)
			testing.expectf(t, s.live == 0 && s.wrong == 0, "%d names: live %d wrong %d", count, s.live, s.wrong)
			// The growths and the copy were each refused above.
			testing.expectf(t, count == 0 || fail_at > 2, "%d names: only %d requests", count, s.asked)
			break
		}
	}
}

@(test)
reservation_takes_unused_numbers :: proc(t: ^testing.T) {
	home := fixture(t, "reserve")
	defer free_all(context.temp_allocator)
	defer erase(home)
	runs := join(home, "/.noko/nokoapp/runs")
	for want in ([?]u64{1, 2}) {
		n, failure := reserve(home)
		testing.expect_value(t, failure.reason, Reason.None)
		testing.expect_value(t, n, want)
	}
	testing.expect(t, posix.mkdir(temp(join(runs, "/9")), mode_bits(0o700)) == .OK)
	n, _ := reserve(home)
	testing.expect_value(t, n, u64(10))
	// A link or a file takes its number too, and is left as it was.
	testing.expect(t, posix.symlink(temp(join(runs, "/1")), temp(join(runs, "/11"))) == .OK)
	n, _ = reserve(home)
	testing.expect_value(t, n, u64(12))
	testing.expect_value(t, mode_of(join(runs, "/11")) & 0o170000, u32(0o120000))
	write_file(t, join(runs, "/13"), 0o600)
	n, _ = reserve(home)
	testing.expect_value(t, n, u64(14))
	list, failure := numbers(home, context.temp_allocator)
	testing.expect_value(t, failure.reason, Reason.None)
	want := [?]u64{14, 13, 12, 11, 10, 9, 2, 1}
	testing.expect_value(t, len(list), len(want))
	for v, i in want {if i < len(list) {testing.expect_value(t, list[i], v)}}
}

@(test)
reserved_folders_are_private_under_any_umask :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for mask in ([?]u16{0o777, 0}) {
		home := fixture(t, "umask")
		previous := posix.umask(mode_bits(mask))
		n, failure := reserve(home)
		posix.umask(previous)
		testing.expect_value(t, failure.reason, Reason.None)
		testing.expect_value(t, n, u64(1))
		testing.expect_value(t, mode_of(join(home, "/.noko/nokoapp/runs/1")), u32(0o040700))
		erase(home)
	}
}

@(test)
empty_and_absent_stores_read_as_nothing :: proc(t: ^testing.T) {
	home := fixture(t, "absent")
	defer free_all(context.temp_allocator)
	defer erase(home)
	list, failure := numbers(home, context.temp_allocator)
	testing.expect_value(t, failure.reason, Reason.None)
	testing.expect_value(t, len(list), 0)
	exact_lists(t)
	facts, fail := inspect(home, 1)
	testing.expect_value(t, fail.reason, Reason.None)
	testing.expect(t, !facts.present)
	testing.expect_value(t, mode_of(join(home, "/.noko")), u32(0))
	_, no_home := reserve("")
	testing.expect_value(t, no_home.reason, Reason.No_Home)
	buf: [64]u8
	path, ok := root("/h", 7, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, path, "/h/.noko/nokoapp/runs/7")
}

@(test)
inspection_tells_unsafe_entries_apart :: proc(t: ^testing.T) {
	home := fixture(t, "inspect")
	defer free_all(context.temp_allocator)
	defer erase(home)
	n, failure := reserve(home)
	testing.expect_value(t, failure.reason, Reason.None)
	runs := join(home, "/.noko/nokoapp/runs")
	empty, fail := inspect(home, n)
	testing.expect_value(t, fail.reason, Reason.None)
	testing.expect(t, empty.present && empty.private && !empty.journal && empty.cause == .None)

	testing.expect(t, posix.symlink(temp(join(runs, "/1")), temp(join(runs, "/2"))) == .OK)
	write_file(t, join(runs, "/3"), 0o600)
	testing.expect(t, posix.mkdir(temp(join(runs, "/4")), mode_bits(0o700)) == .OK)
	testing.expect(t, posix.chmod(temp(join(runs, "/4")), mode_bits(0o755)) == .OK)
	for case_ in ([?]struct {n: u64, cause: approot.Cause} {{2, .Not_Directory}, {3, .Not_Directory}, {4, .Mode}}) {
		facts, _ := inspect(home, case_.n)
		testing.expect(t, facts.present && !facts.private && !facts.inside && !facts.journal)
		testing.expect_value(t, facts.cause, case_.cause)
	}

	// A linked run folder below <N>, then a linked journal.
	testing.expect(t, posix.mkdir(temp(join(runs, "/5")), mode_bits(0o700)) == .OK)
	testing.expect(t, posix.symlink(temp(join(runs, "/1")), temp(join(runs, "/5/0000000000000005"))) == .OK)
	testing.expect(t, posix.mkdir(temp(join(runs, "/6")), mode_bits(0o700)) == .OK)
	testing.expect(t, posix.mkdir(temp(join(runs, "/6/0000000000000006")), mode_bits(0o700)) == .OK)
	write_file(t, join(runs, "/6/target"), 0o600)
	testing.expect(t, posix.symlink(temp(join(runs, "/6/target")), temp(join(runs, "/6/0000000000000006/journal"))) == .OK)
	for number in ([?]u64{5, 6}) {
		facts, _ := inspect(home, number)
		testing.expect(t, facts.present && !facts.private && facts.inside && !facts.journal)
		testing.expect_value(t, facts.cause, approot.Cause.Not_Directory)
	}

	// A private journal and snapshot are reported.
	testing.expect(t, posix.mkdir(temp(join(runs, "/7")), mode_bits(0o700)) == .OK)
	testing.expect(t, posix.mkdir(temp(join(runs, "/7/0000000000000007")), mode_bits(0o700)) == .OK)
	testing.expect(t, posix.mkdir(temp(join(runs, "/7/h-0000000000000007")), mode_bits(0o700)) == .OK)
	write_file(t, join(runs, "/7/0000000000000007/journal"), 0o600)
	write_file(t, join(runs, "/7/h-0000000000000007/snapshot"), 0o600)
	fd := posix.open(temp(join(runs, "/7/h-0000000000000007/snapshot")), {.WRONLY}, {})
	text := "token"
	posix.write(fd, raw_data(text), len(text))
	posix.close(fd)
	recorded, _ := inspect(home, 7)
	testing.expect(t, recorded.private && recorded.journal)
	testing.expect_value(t, recorded.snapshot_n, len(text))
	testing.expect_value(t, string(recorded.snapshot[:recorded.snapshot_n]), text)

	list, _ := numbers(home, context.temp_allocator)
	testing.expect_value(t, len(list), 7)
}
