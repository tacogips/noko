#+test
#+build darwin
package doctorstorage_local

// Real private fixtures below the .raven directory of the working directory.
// The gate runs these from a fresh directory for each build mode.

import ds ".."
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"

@(private = "file")
fixture :: proc(name: string) -> string {
	buf: [4096]u8
	cwd := posix.getcwd(raw_data(buf[:]), size_of(buf))
	root := fmt.tprintf("%s/.raven/%s", cwd, name)
	make_dir(root)
	return root
}

@(private = "file")
make_dir :: proc(path: string) {
	assert(posix.mkdir(fmt.ctprintf("%s", path), transmute(posix.mode_t)u16(0o700)) == .OK)
}

@(private = "file")
make_file :: proc(path: string, size: int) {
	fd := posix.open(fmt.ctprintf("%s", path), {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	assert(i32(fd) >= 0)
	defer posix.close(fd)
	data: [64]u8
	if size > 0 {assert(int(posix.write(fd, raw_data(data[:]), uint(size))) == size)}
}

@(private = "file")
request :: proc(root: string, scope: ds.Scope) -> Request {
	return Request{scope = scope, home = root, working_dir = root, cwd = root}
}

@(test)
test_historical_sizes_and_totals :: proc(t: ^testing.T) {
	root := fixture("sizes")
	make_dir(fmt.tprintf("%s/.noko", root))
	make_dir(fmt.tprintf("%s/.noko/small", root))
	make_dir(fmt.tprintf("%s/.noko/large", root))
	make_file(fmt.tprintf("%s/.noko/small/file", root), 3)
	make_file(fmt.tprintf("%s/.noko/large/file", root), 20)
	report, refusal := observe(request(root, .Project), context.allocator)
	defer report_destroy(&report, context.allocator)
	testing.expect_value(t, refusal, ds.Refusal.None)
	testing.expect_value(t, report.total, u64(23))
	testing.expect_value(t, len(report.rows), 2)
	if len(report.rows) == 2 {testing.expect_value(t, report.rows[0].bytes, u64(20))}
}

@(test)
test_links_and_legacy_are_not_followed :: proc(t: ^testing.T) {
	root := fixture("links")
	make_dir(fmt.tprintf("%s/.riela", root))
	make_dir(fmt.tprintf("%s/.riela/work", root))
	make_dir(fmt.tprintf("%s/.riela/work/.noko", root))
	make_file(fmt.tprintf("%s/.riela/work/.noko/secret", root), 9)
	make_dir(fmt.tprintf("%s/.noko", root))
	assert(posix.symlink(fmt.ctprintf("%s/.riela", root), fmt.ctprintf("%s/.noko/live", root)) == .OK)
	assert(posix.symlink("missing", fmt.ctprintf("%s/.noko/dangling", root)) == .OK)

	report, refusal := observe(request(root, .Project), context.allocator)
	defer report_destroy(&report, context.allocator)
	testing.expect_value(t, refusal, ds.Refusal.None)
	testing.expect_value(t, report.total, u64(0))
	testing.expect_value(t, len(report.rows), 2)
	testing.expect(t, report.legacy_present && !report.legacy_symlink)

	req := request(root, .Project)
	req.working_dir = fmt.tprintf("%s/.riela/work", root)
	overlap, second := observe(req, context.allocator)
	defer report_destroy(&overlap, context.allocator)
	testing.expect_value(t, second, ds.Refusal.None)
	testing.expect_value(t, len(overlap.rows), 0)
	testing.expect(t, overlap.diagnostics[.Storage][.Legacy_Excluded] > 0)
}

@(test)
test_depth_boundary :: proc(t: ^testing.T) {
	root := fixture("depth")
	make_dir(fmt.tprintf("%s/.noko", root))
	path := fmt.tprintf("%s/.noko/deep", root)
	make_dir(path)
	for _ in 1 ..< 64 {
		path = fmt.tprintf("%s/d", path)
		make_dir(path)
	}
	make_file(fmt.tprintf("%s/admitted", path), 7)
	make_dir(fmt.tprintf("%s/e", path))
	make_file(fmt.tprintf("%s/e/excluded", path), 9)
	report, refusal := observe(request(root, .Project), context.allocator)
	defer report_destroy(&report, context.allocator)
	testing.expect_value(t, refusal, ds.Refusal.None)
	testing.expect_value(t, report.total, u64(7))
	testing.expect_value(t, report.diagnostics[.Storage][.Depth_Cutoff], u32(1))
}

@(test)
test_interrupted_and_failed_reads_keep_completed_work :: proc(t: ^testing.T) {
	when FAULTS {
		root := fixture("faults")
		make_dir(fmt.tprintf("%s/.noko", root))
		make_dir(fmt.tprintf("%s/.noko/broken", root))
		for name in ([]string{"a", "b", "c"}) {make_file(fmt.tprintf("%s/.noko/broken/%s", root, name), 5)}
		make_file(fmt.tprintf("%s/.noko/sibling", root), 4)
		make_file(fmt.tprintf("%s/.noko/unstatable", root), 6)

		fault_interrupt_dir, fault_interrupt_after, fault_stat_name = "broken", 1, "unstatable"
		report, refusal := observe(request(root, .Project), context.allocator)
		fault_interrupt_dir, fault_interrupt_after, fault_stat_name = "", 0, ""
		defer report_destroy(&report, context.allocator)
		testing.expect_value(t, refusal, ds.Refusal.None)
		testing.expect_value(t, len(report.rows), 3)
		// One file of the interrupted directory is counted once, plus the sibling.
		testing.expect_value(t, report.total, u64(9))
		testing.expect_value(t, report.diagnostics[.Storage][.Interrupted], u32(1))
		testing.expect_value(t, report.diagnostics[.Storage][.Stat_Failed], u32(1))

		restored, again := observe(request(root, .Project), context.allocator)
		defer report_destroy(&restored, context.allocator)
		testing.expect_value(t, again, ds.Refusal.None)
		testing.expect_value(t, restored.total, u64(25))
	} else {
		testing.fail_now(t, "build with -define:DOCTORSTORAGE_FAULTS=true")
	}
}

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                     old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// open and dup take the lowest free number, so a leaked descriptor moves it.
@(private = "file")
lowest_free_fd :: proc() -> posix.FD {
	fd := posix.dup(2)
	assert(i32(fd) >= 0)
	posix.close(fd)
	return fd
}

@(test)
test_every_allocation_failure_refuses_and_releases :: proc(t: ^testing.T) {
	root := fixture("alloc")
	make_dir(fmt.tprintf("%s/.noko", root))
	make_dir(fmt.tprintf("%s/.noko/packages", root))
	make_file(fmt.tprintf("%s/.noko/data", root), 2)
	completed := false
	free_before := lowest_free_fd()
	for allowed in 0 ..< 400 {
		state := Failing{context.allocator, allowed}
		allocator := mem.Allocator{failing_proc, &state}
		report, refusal := observe(request(root, .Project), allocator)
		if refusal == .None {
			testing.expect_value(t, report.total, u64(2))
			report_destroy(&report, allocator)
			completed = true
			break
		}
		testing.expect_value(t, refusal, ds.Refusal.Allocation)
		testing.expect_value(t, len(report.rows), 0)
	}
	testing.expect(t, completed)
	// Every refused attempt and the completed one closed what it opened.
	testing.expect_value(t, lowest_free_fd(), free_before)
}

@(test)
test_base_paths_are_required :: proc(t: ^testing.T) {
	report, refusal := observe(Request{home = "relative", working_dir = "/", cwd = "/"}, context.allocator)
	testing.expect_value(t, refusal, ds.Refusal.Base_Path)
	testing.expect_value(t, len(report.rows), 0)
}
