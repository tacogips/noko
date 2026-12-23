#+test
#+build darwin
package runhost

// Directory reads over real private stores written by the production durable
// dispatch. Clocks, boot ids and sources are injected at the platform seam.
// IO, allocation and membership faults below are injected, not process faults.

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import sd "../sessiondirectory"

@(private = "file")
DT_OK :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"SENTINEL-go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
@(private = "file")
DT_FAIL :: `{"format":"noko-local-v1","id":"other","entryStepId":"start","nodes":[{"id":"seed","kind":"fail"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
Dt_Ctx :: struct {
	using bar: Bar_Ctx, // bar_write reads the context as a Bar_Ctx
	start:     u64,
	boot:      u8,
	source:    string,
}

@(private = "file")
dt_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	c := (^Dt_Ctx)(ctx)
	buf, err := make([]u8, len(c.source), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, c.source)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
dt_now :: proc(ctx: rawptr) -> (u64, bool) {return (^Dt_Ctx)(ctx).start, true}
@(private = "file")
dt_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {return arr16((^Dt_Ctx)(ctx).boot), true}

@(private = "file")
dt_run :: proc(t: ^testing.T, root, id: string, start: u64, source := DT_OK, boot := u8(1)) {
	c := new(Dt_Ctx)
	defer free(c)
	c.start, c.boot, c.source = start, boot, source
	platform := Platform {
		ctx = c, write = bar_write, snapshot = dt_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = dt_now, boot_uuid = dt_boot,
	}
	req, kind := parse_request("run", {"--store", root, "--run-id", id, "wf.json"})
	testing.expect(t, kind == .Ok)
	out: Report
	_ = execute(req, platform, context.allocator, &out)
}

@(private = "file")
dt_ids :: proc(t: ^testing.T, page: sd.Page, want: []u64, loc := #caller_location) {
	testing.expect_value(t, page.count, len(want), loc = loc)
	for id, i in want {
		testing.expect_value(t, page.items[i].run_id, id, loc = loc)
	}
}

@(private = "file")
dt_open_descriptors :: proc() -> (n: int) {
	for fd in 0 ..< 256 {
		if posix.fcntl(posix.FD(fd), .GETFD) != -1 {n += 1}
	}
	return
}

@(private = "file")
dt_refused :: proc(t: ^testing.T, root: string, loc := #caller_location) {
	page, reason := session_directory(root, {op = .List, limit = 10}, context.allocator)
	testing.expect_value(t, reason, sd.Reason.Unavailable, loc = loc)
	testing.expect(t, page == sd.Page{}, loc = loc)
}

@(private = "file")
dt_overwrite :: proc(t: ^testing.T, path: cstring, data: string) {
	fd := posix.open(path, {.WRONLY, .TRUNC})
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	bytes := transmute([]u8)data
	testing.expect(t, write_all_fd(i32(fd), bytes))
}

@(test)
session_directory_orders_filters_and_releases_descriptors :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-dir-order-XXXXXX")
	empty, none := session_directory(root, {op = .List, limit = 10}, context.allocator)
	testing.expect_value(t, none, sd.Reason.None)
	dt_ids(t, empty, {})
	dt_run(t, root, "10", 500)
	dt_run(t, root, "2", 500)
	dt_run(t, root, "3", 400)
	dt_run(t, root, "7", 600, DT_FAIL)
	before := dt_open_descriptors()
	page, reason := session_directory(root, {op = .List, limit = 10}, context.allocator)
	testing.expect_value(t, reason, sd.Reason.None)
	dt_ids(t, page, {7, 2, 10, 3})
	testing.expect_value(t, page.items[0].status, sd.Status.Failed)
	testing.expect_value(t, page.items[1].status, sd.Status.Completed)
	testing.expect_value(t, string(page.items[0].workflow[:page.items[0].workflow_len]), "other")
	latest, l := session_directory(root, {op = .Latest, workflow = "test"}, context.allocator)
	testing.expect_value(t, l, sd.Reason.None)
	dt_ids(t, latest, {2})
	next, n := session_directory(root, {op = .List, workflow = "test", limit = 1, after = 2}, context.allocator)
	testing.expect_value(t, n, sd.Reason.None)
	dt_ids(t, next, {10})
	_, gone := session_directory(root, {op = .List, workflow = "test", limit = 1, after = 7}, context.allocator)
	testing.expect_value(t, gone, sd.Reason.Unavailable)
	testing.expect_value(t, dt_open_descriptors(), before)
}

@(test)
session_directory_refuses_latest_across_boots :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-dir-boot-XXXXXX")
	dt_run(t, root, "1", 900, boot = 2)
	dt_run(t, root, "2", 100, boot = 1)
	page, reason := session_directory(root, {op = .List, limit = 10}, context.allocator)
	testing.expect_value(t, reason, sd.Reason.None)
	dt_ids(t, page, {2, 1})
	_, latest := session_directory(root, {op = .Latest}, context.allocator)
	testing.expect_value(t, latest, sd.Reason.Unavailable)
}

@(test)
session_directory_fails_closed_on_bad_entries_and_bytes :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-dir-bad-XXXXXX")
	dt_run(t, root, "1", 900)
	dt_run(t, root, "2", 100)

	// Unrelated entries are ignored without being opened.
	note := fmt.ctprintf("%s/notes.txt", root)
	testing.expect(t, posix.mkdir(note, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	page, reason := session_directory(root, {op = .List, limit = 10}, context.allocator)
	testing.expect_value(t, reason, sd.Reason.None)
	dt_ids(t, page, {1, 2})

	for name in ([]string{"h-0000000000000000", "h-short", "000000000000000A", "00000000000000ff", "h-00000000000000ff"}) {
		path := fmt.ctprintf("%s/%s", root, name)
		testing.expect(t, posix.mkdir(path, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
		dt_refused(t, root)
		testing.expect(t, posix.rmdir(path) == .OK)
	}

	// The tail candidate is invalid although the first page would be full.
	source := fmt.ctprintf("%s/h-0000000000000002/source", root)
	dt_overwrite(t, source, DT_FAIL)
	short, why := session_directory(root, {op = .List, limit = 1}, context.allocator)
	testing.expect_value(t, why, sd.Reason.Unavailable)
	testing.expect(t, short == sd.Page{})
	dt_overwrite(t, source, DT_OK)
	_, restored := session_directory(root, {op = .List, limit = 1}, context.allocator)
	testing.expect_value(t, restored, sd.Reason.None)

	journal := fmt.ctprintf("%s/0000000000000002/journal", root)
	testing.expect(t, posix.truncate(journal, 100) == .OK)
	dt_refused(t, root)
}

@(test)
session_directory_refuses_shared_and_missing_roots :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-dir-root-XXXXXX")
	dt_refused(t, fmt.tprintf("%s/absent", root))
	link := fmt.ctprintf("%s-link", root)
	testing.expect(t, posix.symlink(fmt.ctprintf("%s", root), link) == .OK)
	dt_refused(t, string(link))
	testing.expect(t, posix.chmod(fmt.ctprintf("%s", root), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}) == .OK)
	dt_refused(t, root)
}

@(private = "file")
Dt_Fault :: struct {
	point: Directory_Point,
	add:   cstring, // directory created at the point, or nil to fail the read
}

@(private = "file")
dt_fault :: proc(ctx: rawptr, point: Directory_Point, run_id: u64) -> bool {
	f := (^Dt_Fault)(ctx)
	if point != f.point {return true}
	if f.add == nil {return false}
	_ = posix.mkdir(f.add, {.IRUSR, .IWUSR, .IXUSR})
	return true
}

// Each change below happens after every candidate was confirmed.
@(private = "file")
Dt_Swap :: struct {
	from, to: [2]cstring, // renames applied in order, nil entries are skipped
	make:     cstring,    // private directory created afterwards, or nil
	ok:       bool,
}

@(private = "file")
dt_swap :: proc(ctx: rawptr, point: Directory_Point, run_id: u64) -> bool {
	s := (^Dt_Swap)(ctx)
	if point != .Before_Release {return true}
	s.ok = true
	for from, i in s.from {
		if from != nil {s.ok = posix.rename(from, s.to[i]) == 0 && s.ok}
	}
	if s.make != nil {s.ok = posix.mkdir(s.make, {.IRUSR, .IWUSR, .IXUSR}) == .OK && s.ok}
	return true
}

@(test)
session_directory_refuses_replacement_during_a_read :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-dir-swap-XXXXXX")
	dt_run(t, root, "1", 900)
	request := sd.Request{op = .List, limit = 10}
	before := dt_open_descriptors()
	croot := fmt.ctprintf("%s", root)
	moved := fmt.ctprintf("%s-moved", root)
	run := fmt.ctprintf("%s/0000000000000001", root)
	host := fmt.ctprintf("%s/h-0000000000000001", root)
	gone_run := fmt.ctprintf("%s/gone-run", root)
	gone_host := fmt.ctprintf("%s/gone-host", root)

	// Repeating the refusal shows that cleanup leaves nothing behind.
	for _ in 0 ..< 3 {
		// Another private directory takes the root path.
		swap := Dt_Swap{from = {croot, nil}, to = {moved, nil}, make = croot}
		page, reason := session_directory_observed(root, request, context.allocator, dt_swap, &swap)
		testing.expect(t, swap.ok)
		testing.expect_value(t, reason, sd.Reason.Unavailable)
		testing.expect(t, page == sd.Page{})
		testing.expect(t, posix.rmdir(croot) == .OK)
		testing.expect(t, posix.rename(moved, croot) == 0)

		// A confirmed member leaves the store as a whole pair.
		drop := Dt_Swap{from = {run, host}, to = {gone_run, gone_host}}
		page, reason = session_directory_observed(root, request, context.allocator, dt_swap, &drop)
		testing.expect(t, drop.ok)
		testing.expect_value(t, reason, sd.Reason.Unavailable)
		testing.expect(t, page == sd.Page{})
		testing.expect(t, posix.rename(gone_run, run) == 0)
		testing.expect(t, posix.rename(gone_host, host) == 0)

		restored, ok := session_directory(root, request, context.allocator)
		testing.expect_value(t, ok, sd.Reason.None)
		dt_ids(t, restored, {1})
		testing.expect_value(t, dt_open_descriptors(), before)
	}
}

@(private = "file")
Dt_Alloc :: struct {
	inner: mem.Allocator,
	left:  int,
}

@(private = "file")
dt_alloc_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	a := (^Dt_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if a.left == 0 {return nil, .Out_Of_Memory}
		a.left -= 1
	}
	return a.inner.procedure(a.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
session_directory_injected_faults_release_everything :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-dir-fault-XXXXXX")
	dt_run(t, root, "1", 900)
	request := sd.Request{op = .List, limit = 10}
	before := dt_open_descriptors()

	added := fmt.ctprintf("%s/h-00000000000000ee", root)
	faults := []Dt_Fault{{.Candidate, nil}, {.Before_Release, nil}, {.Before_Release, added}}
	for &f in faults {
		page, reason := session_directory_observed(root, request, context.allocator, dt_fault, &f)
		testing.expect_value(t, reason, sd.Reason.Unavailable)
		testing.expect(t, page == sd.Page{})
		testing.expect_value(t, dt_open_descriptors(), before)
	}
	testing.expect(t, posix.rmdir(added) == .OK)

	succeeded := false
	for allowed in 0 ..< 512 {
		failing := Dt_Alloc{inner = context.allocator, left = allowed}
		page, reason := session_directory(root, request, mem.Allocator{dt_alloc_proc, &failing})
		testing.expect_value(t, dt_open_descriptors(), before)
		if reason == .None {
			dt_ids(t, page, {1})
			succeeded = true
			break
		}
		testing.expect(t, page == sd.Page{})
	}
	testing.expect(t, succeeded)
}
