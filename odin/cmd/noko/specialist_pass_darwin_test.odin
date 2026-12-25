#+test
#+build darwin
package main

// The jobs of a Matrix pass over a real catalog and a real job store, with the
// delivery lane replaced by a counter. TMPDIR must have no ancestor that others
// can write; the gate supplies a private one.

import catalog "../../catalog"
import flowrun "../../flowrun"
import cli "../../specialistcli"
import host "../../specialisthost"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
PLAIN :: `{"format":"noko-local-v1","id":"plain","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
ECHO :: `{"format":"noko-local-v1","id":"echo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"{{message}}"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
FAILS :: `{"format":"noko-local-v1","id":"fails","entryStepId":"s","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
RUN_PLAIN :: `{"workflow":"plain"}`
@(private = "file")
RUN_ECHO :: `{"body":"hello","workflow":"echo"}`
@(private = "file")
RUN_FAILS :: `{"workflow":"fails"}`
@(private = "file")
RUN_MISSING :: `{"workflow":"missing"}`

// lifetime: the test that declares a fixture owns it until its pass_close.
// command, faults, store, other and the lists are borrowed by ctx, lease and
// report, which are members and end with it.
@(private = "file")
Pass_Fixture :: struct {
	base, wd, jobs: string, // temporary allocator
	command:        cli.Command,
	ctx:            Spec_Context,
	faults:         Spec_Faults,
	store, other:   host.Store, // other is the connection of a second coordinator
	lease:          Spec_Lease,
	report:         Spec_Report,
	work:           [dynamic]Spec_Work,
	deliveries:     int,
	// What the seams saw.
	reads:          int,
	claims:         Claim_Hook,
}

// The before_claim hook and the takeover by B. A zero status is Ok, so only
// superseded says that both steps ran and succeeded.
@(private = "file")
Claim_Hook :: struct {
	calls:            int,
	first_was_a:      bool,
	renewed_ms:       u64, // of A, when the hook ran first
	expired, leased:  host.Status,
	taken:            host.Lease, // the lease of B
	superseded:       bool,
}

// lifetime: the state that the seams reach. The test that opened the fixture
// owns it; pass_close clears the pointer before the fixture ends. Each test runs
// on one thread and a seam runs on the thread of its pass.
@(private = "file", thread_local)
seam_fixture: ^Pass_Fixture

@(private = "file")
directory :: proc(t: ^testing.T, path: string) {
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
}

@(private = "file")
joined :: proc(a, b: string) -> string {
	return strings.concatenate({a, b}, context.temp_allocator)
}

@(private = "file")
Directories :: struct {
	config, store: i32, // -1 while not open
}

// lifetime: data is borrowed for the call of the opener only.
@(private = "file")
Directory_Open :: proc(data: rawptr, path: string) -> i32

@(private = "file")
open_directory :: proc(data: rawptr, path: string) -> i32 {
	return catalog_directory(path)
}

// Stops at the first failure. What is open then stays in dirs for the caller,
// who registers directories_close before this call.
@(private = "file")
directories_open :: proc(dirs: ^Directories, config, store: string, open: Directory_Open, data: rawptr) -> bool {
	dirs.config = open(data, config)
	if dirs.config < 0 {return false}
	dirs.store = open(data, store)
	return dirs.store >= 0
}

@(private = "file")
directories_close :: proc(t: ^testing.T, dirs: ^Directories) {
	for fd in ([2]^i32{&dirs.config, &dirs.store}) {
		if fd^ >= 0 {testing.expect_value(t, posix.close(posix.FD(fd^)), posix.result.OK)}
		fd^ = -1
	}
}

@(private = "file")
open_catalog :: proc(t: ^testing.T, f: ^Pass_Fixture) -> bool {
	dirs := Directories{-1, -1}
	defer directories_close(t, &dirs)
	opened_both := directories_open(&dirs, joined(f.wd, "/.noko/config"), joined(f.wd, "/state"), open_directory, nil)
	if !testing.expect(t, opened_both) {return false}
	config, store := dirs.config, dirs.store
	config_stat, store_stat: posix.stat_t
	stated := posix.fstat(posix.FD(config), &config_stat) == .OK && posix.fstat(posix.FD(store), &store_stat) == .OK
	if !testing.expect(t, stated) {return false}
	root := catalog.Verified_Root{store_fd = store, config_fd = config, device = u64(store_stat.st_dev), inode = u64(store_stat.st_ino), config_device = u64(config_stat.st_dev), config_inode = u64(config_stat.st_ino)}
	owner, opened := catalog.open(root, .Init, context.allocator)
	if !testing.expect_value(t, opened, catalog.Error.None) {return false}
	items := [3]catalog.Change_Item {
		{id = "plain", bytes = transmute([]u8)string(PLAIN)},
		{id = "echo", bytes = transmute([]u8)string(ECHO)},
		{id = "fails", bytes = transmute([]u8)string(FAILS)},
	}
	key: catalog.Request_ID
	key[0] = 1
	receipt, applied := catalog.apply(&owner, catalog.Caller{principal = "local", author = true}, key, catalog.Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
	testing.expect_value(t, applied, catalog.Error.None)
	if applied == .None {release_receipt(&receipt)}
	testing.expect_value(t, catalog.close(&owner), catalog.Error.None)
	return applied == .None
}

// lifetime: data is the fixture of the pass, borrowed for this call only.
@(private = "file")
count_delivery :: proc(data: rawptr) -> string {
	(^Pass_Fixture)(data).deliveries += 1
	return ""
}

// jobs are task id and payload pairs. "A" holds a normal lease; supersede makes
// it stale exactly when a test says so.
@(private = "file")
pass_open :: proc(t: ^testing.T, f: ^Pass_Fixture, jobs: [][2]string) -> bool {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	resolved: [posix.PATH_MAX]u8
	if posix.realpath(strings.clone_to_cstring(base, context.temp_allocator), raw_data(resolved[:])) == nil {
		testing.fail_now(t, "cannot resolve TMPDIR")
	}
	template := strings.concatenate({string(cstring(raw_data(resolved[:]))), "/specialist-pass.XXXXXX", "\x00"}, context.temp_allocator)
	made := posix.mkdtemp(raw_data(template))
	if !testing.expect(t, made != nil) {return false}
	f.base = string(made)
	f.wd, f.jobs = joined(f.base, "/wd"), joined(f.base, "/jobs")
	// Parents come before their children.
	for leaf in ([4]string{"", "/.noko", "/.noko/config", "/state"}) {
		directory(t, joined(f.wd, leaf))
	}
	directory(t, f.jobs)
	if !open_catalog(t, f) {return false}
	status: host.Status
	f.store, status = host.open_store(f.jobs, .Create, catalog_directory)
	if !testing.expect_value(t, status, host.Status.Ok) {return false}
	f.other, status = host.open_store(f.jobs, .Write, catalog_directory)
	if !testing.expect_value(t, status, host.Status.Ok) {return false}
	for job in jobs {
		_, ingested := host.ingest_mock_event(&f.store, job[0], "mock", job[0], job[1], "pass", job[0])
		testing.expect_value(t, ingested, host.Status.Ok)
	}
	lease, leased := host.acquire_lease(&f.store, LEASE_NAME, "A", 30)
	testing.expect_value(t, leased, host.Status.Ok)
	// Freshly renewed, as after the renewal of the step before.
	f.lease = {&f.store, "A", lease.generation, flowrun.darwin_now_ms(nil)}
	f.ctx = {command = &f.command, cwd = f.wd, job_root = f.jobs, specialist_test_hooks = &f.faults}
	f.report = {
		accepted      = make([dynamic]string, context.temp_allocator),
		continuations = make([dynamic]string, context.temp_allocator),
		executed      = make([dynamic]string, context.temp_allocator),
		delivered     = make([dynamic]string, context.temp_allocator),
	}
	f.work = make([dynamic]Spec_Work, context.temp_allocator)
	seam_fixture = f
	return true
}

@(private = "file")
pass_release_work :: proc(f: ^Pass_Fixture) {
	for &item in f.work {flowrun.plan_release(&item.prepared.plan)}
	clear(&f.work)
}

@(private = "file")
pass_close :: proc(f: ^Pass_Fixture) {
	pass_release_work(f)
	host.close_store(&f.store)
	host.close_store(&f.other)
	if f.base != "" {_ = os.remove_all(f.base)}
	if seam_fixture == f {seam_fixture = nil}
}

@(private = "file")
pass :: proc(f: ^Pass_Fixture) -> string {
	return spec_matrix_jobs(&f.ctx, &f.store, &f.lease, &f.work, &f.report, f, count_delivery)
}

@(private = "file")
expect_job :: proc(t: ^testing.T, f: ^Pass_Fixture, id, state: string, version: i64, loc := #caller_location) {
	task, status := host.task_read(&f.other, id)
	testing.expect_value(t, status, host.Status.Ok, loc = loc)
	testing.expect_value(t, task.state, state, loc = loc)
	testing.expect_value(t, task.version, version, loc = loc)
}

// Rows of the task in the outbox. The mock delivery sends each pending one, so
// this is the last look at a task.
@(private = "file")
outbox_rows :: proc(t: ^testing.T, f: ^Pass_Fixture, id: string) -> int {
	sent, status := host.deliver_mock_outbox(&f.other, id)
	testing.expect_value(t, status, host.Status.Ok)
	return len(sent)
}

// Ends the lease of A as time would, without waiting, and gives it to B.
@(private = "file")
supersede :: proc(f: ^Pass_Fixture) {
	hook := &f.claims
	hook.expired = host.renew_lease(&f.other, LEASE_NAME, "A", f.lease.generation, -5)
	hook.taken, hook.leased = host.acquire_lease(&f.other, LEASE_NAME, "B", 30)
	hook.superseded = hook.expired == .Ok && hook.leased == .Ok && hook.taken.generation > f.lease.generation
}

// lifetime: dispatch_id is borrowed for this call only.
@(private = "file")
take_over :: proc(dispatch_id: string) {
	f := seam_fixture
	f.claims.calls += 1
	if f.claims.calls > 1 {return}
	f.claims.first_was_a = dispatch_id == "a"
	f.claims.renewed_ms = f.lease.renewed_ms
	supersede(f)
}

@(private = "file")
cancel_c :: proc(t: ^testing.T, f: ^Pass_Fixture) {
	_, status := host.cancel(&f.other, "c")
	testing.expect_value(t, status, host.Status.Ok)
}

// Job a is claimed, b waits behind it and c was cancelled before it started. A
// pass that lost its authority touches neither b nor c and sends nothing.
@(test)
specialist_pass_stops_once_on_lost_authority :: proc(t: ^testing.T) {
	Case :: enum {
		Cached_Renewal, // the pass trusts a renewal it just made
		Real_Renewal, // the pass renews in the store and then loses the lease
		Failed_Renewal, // B holds the lease before the pass
	}
	for c in Case {
		f: Pass_Fixture
		defer pass_close(&f)
		if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"b", RUN_PLAIN}, {"c", RUN_PLAIN}}) {return}
		cancel_c(t, &f)
		f.faults.before_claim = take_over
		if c == .Failed_Renewal {supersede(&f)}
		if c != .Cached_Renewal {f.lease.renewed_ms = 0}
		testing.expect_value(t, pass(&f), "specialist service lease is held")
		testing.expect_value(t, f.claims.calls, 0 if c == .Failed_Renewal else 1)
		testing.expect_value(t, f.claims.first_was_a, c != .Failed_Renewal)
		if c == .Real_Renewal {testing.expect(t, f.claims.renewed_ms != 0)}
		testing.expect_value(t, f.claims.expired, host.Status.Ok)
		testing.expect_value(t, f.claims.leased, host.Status.Ok)
		testing.expect(t, f.claims.superseded)
		testing.expect_value(t, f.deliveries, 0)
		testing.expect_value(t, len(f.report.executed), 0)
		expect_job(t, &f, "a", "queued", 0)
		expect_job(t, &f, "b", "queued", 0)
		expect_job(t, &f, "c", "cancel_requested", 1)
		// B claims what A left, once.
		claim := host.Lease_Claim{LEASE_NAME, "B", f.claims.taken.generation}
		_, claimed := host.start_dispatch(&f.other, "a", claim)
		testing.expect_value(t, claimed, host.Status.Ok)
		_, again := host.start_dispatch(&f.other, "a", claim)
		testing.expect_value(t, again, host.Status.Invalid_Transition)
		// The submit and the cancel: nothing settled c.
		testing.expect_value(t, outbox_rows(t, &f, "c"), 2)
	}
}

@(private = "file")
unreadable :: proc(store: ^host.Store, task_id: string) -> (bool, host.Status) {
	seam_fixture.reads += 1
	return false, .Store_Failed
}

// The first read is good and a cancel commits right after it, so that the finish
// is refused. The second read fails.
@(private = "file")
unreadable_recheck :: proc(store: ^host.Store, task_id: string) -> (bool, host.Status) {
	seam_fixture.reads += 1
	if seam_fixture.reads > 1 {return false, .Store_Failed}
	requested, status := host.is_cancel_requested(store, task_id)
	_, cancelled := host.cancel(&seam_fixture.other, task_id)
	assert(cancelled == .Ok)
	return requested, status
}

@(test)
specialist_pass_stops_on_an_unknown_state :: proc(t: ^testing.T) {
	Case :: struct {
		read:    host.Cancel_Read,
		reads:   int,
		state:   string,
		version: i64,
	}
	// The claim leaves version 2; the cancel of the second case adds one.
	for c in ([2]Case{{unreadable, 1, "running", 2}, {unreadable_recheck, 2, "cancel_requested", 3}}) {
		f: Pass_Fixture
		defer pass_close(&f)
		if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"b", RUN_PLAIN}, {"c", RUN_PLAIN}}) {return}
		cancel_c(t, &f)
		f.faults.cancel_read = c.read
		testing.expect_value(t, pass(&f), "state store failed")
		testing.expect_value(t, f.reads, c.reads)
		testing.expect_value(t, f.deliveries, 0)
		testing.expect_value(t, len(f.report.executed), 0)
		expect_job(t, &f, "a", c.state, c.version)
		expect_job(t, &f, "b", "queued", 0)
		expect_job(t, &f, "c", "cancel_requested", 1)
		// The lease is healthy, so only the unknown state stopped the pass.
		testing.expect(t, spec_lease_renew(&f.lease, true))
		// Nothing runs the effect again.
		_, again := host.start_dispatch(&f.store, "a")
		testing.expect_value(t, again, host.Status.Invalid_Transition)
	}
}

@(private = "file")
unsettled :: proc(store: ^host.Store, limit: i64) -> (i64, host.Status) {
	return 0, .Store_Failed
}

@(test)
specialist_pass_delivers_after_a_failed_job_only :: proc(t: ^testing.T) {
	Case :: struct {
		first:           string,
		broken_settle:   bool,
		prefix:          string,
		deliveries:      int,
		executed:        int,
		a, b:            string,
		b_version:       i64,
	}
	for c in ([4]Case {
		{RUN_PLAIN, false, "", 1, 2, "completed", "completed", 3},
		{RUN_FAILS, false, "specialist workflow did not complete: ", 1, 0, "failed", "queued", 0},
		// A failed settlement stops the send, also after a job that failed.
		{RUN_FAILS, true, "specialist workflow did not complete: ", 0, 0, "failed", "queued", 0},
		{RUN_PLAIN, true, "state store failed", 0, 2, "completed", "completed", 3},
	}) {
		f: Pass_Fixture
		defer pass_close(&f)
		if !pass_open(t, &f, {{"a", c.first}, {"b", RUN_PLAIN}}) {return}
		if c.broken_settle {f.faults.settle = unsettled}
		reason := pass(&f)
		if c.prefix == "" {
			testing.expect_value(t, reason, "")
		} else {
			testing.expect(t, strings.has_prefix(reason, c.prefix), reason)
		}
		testing.expect_value(t, f.deliveries, c.deliveries)
		testing.expect_value(t, len(f.report.executed), c.executed)
		expect_job(t, &f, "a", c.a, 3)
		expect_job(t, &f, "b", c.b, c.b_version)
	}
}

@(test)
specialist_preflight_skips_a_refused_middle_job :: proc(t: ^testing.T) {
	f: Pass_Fixture
	defer pass_close(&f)
	if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"b", RUN_MISSING}, {"c", RUN_ECHO}}) {return}
	// Strict mode ends at the refused job.
	reason, fatal := spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, "workflow selection failed")
	testing.expect(t, !fatal)
	testing.expect_value(t, len(f.work), 1)
	pass_release_work(&f)
	testing.expect_value(t, pass(&f), "workflow selection failed")
	testing.expect_value(t, f.deliveries, 1)
	testing.expect_value(t, len(f.report.executed), 2)
	expect_job(t, &f, "a", "completed", 3)
	expect_job(t, &f, "b", "queued", 0)
	expect_job(t, &f, "c", "completed", 3)
}

// Fails one plan allocation, counted from one, over a tracking allocator that
// sees leaks and bad releases.
// lifetime: the loop iteration that declares it owns it. It releases every plan
// and clears faults.plans before the allocator ends.
@(private = "file")
Plan_Memory :: struct {
	tracking:       mem.Tracking_Allocator,
	calls, fail_at: int,
}

@(private = "file")
plan_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Plan_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		m.calls += 1
		if m.calls == m.fail_at {return nil, .Out_Of_Memory}
	}
	inner := mem.tracking_allocator(&m.tracking)
	return inner.procedure(inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// Job a takes a plan and its pool. Job c takes the same for the source as stored
// and again for the source with the message in it.
@(test)
specialist_preflight_stops_when_a_plan_does_not_fit :: proc(t: ^testing.T) {
	ALLOCATIONS :: 6
	f: Pass_Fixture
	defer pass_close(&f)
	if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"c", RUN_ECHO}}) {return}
	for fail_at in 0 ..= ALLOCATIONS {
		memory := Plan_Memory{fail_at = fail_at}
		mem.tracking_allocator_init(&memory.tracking, context.allocator)
		memory.tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
		defer mem.tracking_allocator_destroy(&memory.tracking)
		// Before the allocator ends; the plans are released by then.
		defer f.faults.plans = {}
		f.faults.plans = {plan_proc, &memory}
		prefix := 0 if fail_at == 1 || fail_at == 2 else 1
		for skip in ([2]bool{false, true}) {
			memory.calls = 0
			reason, fatal := spec_queued_work(&f.ctx, &f.work, skip)
			testing.expect_value(t, fatal, fail_at != 0)
			testing.expect_value(t, reason, "out of memory" if fail_at != 0 else "")
			testing.expect_value(t, len(f.work), prefix if fail_at != 0 else 2)
			if fail_at == 0 {testing.expect_value(t, memory.calls, ALLOCATIONS)}
			pass_release_work(&f)
			testing.expect_value(t, len(memory.tracking.allocation_map), 0)
			testing.expect_value(t, len(memory.tracking.bad_free_array), 0)
		}
		if fail_at == 0 {continue}
		// The pass starts and sends nothing.
		memory.calls = 0
		testing.expect_value(t, pass(&f), "out of memory")
		pass_release_work(&f)
		testing.expect_value(t, f.deliveries, 0)
		testing.expect_value(t, len(f.report.executed), 0)
		testing.expect_value(t, len(memory.tracking.allocation_map), 0)
		testing.expect_value(t, len(memory.tracking.bad_free_array), 0)
		expect_job(t, &f, "a", "queued", 0)
		expect_job(t, &f, "c", "queued", 0)
	}
}

// Answers every open before fail_at with a real descriptor of path.
// lifetime: the test owns it; directories_open borrows it for one call.
@(private = "file")
Fake_Open :: struct {
	calls, fail_at: int,
	first:          i32,
}

@(private = "file")
fake_open :: proc(data: rawptr, path: string) -> i32 {
	fake := (^Fake_Open)(data)
	fake.calls += 1
	if fake.calls == fake.fail_at {return -1}
	fd := catalog_directory(path)
	if fake.calls == 1 {fake.first = fd}
	return fd
}

@(test)
specialist_pass_fixture_closes_what_it_opened :: proc(t: ^testing.T) {
	f: Pass_Fixture
	defer pass_close(&f)
	if !pass_open(t, &f, {}) {return}
	config, store := joined(f.wd, "/.noko/config"), joined(f.wd, "/state")
	for fail_at in 1 ..= 2 {
		fake := Fake_Open{fail_at = fail_at, first = -1}
		dirs := Directories{-1, -1}
		testing.expect(t, !directories_open(&dirs, config, store, fake_open, &fake))
		testing.expect_value(t, fake.calls, fail_at)
		testing.expect_value(t, dirs.store, -1)
		testing.expect_value(t, dirs.config >= 0, fail_at == 2)
		directories_close(t, &dirs)
		testing.expect_value(t, dirs.config, -1)
		if fail_at == 2 && testing.expect(t, fake.first >= 0) {
			// Nothing else opens here, so the number was not taken again.
			closed: posix.stat_t
			testing.expect_value(t, posix.fstat(posix.FD(fake.first), &closed), posix.result.FAIL)
			testing.expect_value(t, posix.errno(), posix.Errno.EBADF)
		}
	}
}

@(test)
specialist_pass_fixture_leaves_no_state :: proc(t: ^testing.T) {
	first: Pass_Fixture
	if !pass_open(t, &first, {{"a", RUN_PLAIN}}) {
		pass_close(&first)
		return
	}
	first.faults.before_claim = take_over
	testing.expect_value(t, pass(&first), "specialist service lease is held")
	testing.expect_value(t, first.claims.calls, 1)
	pass_close(&first)
	testing.expect(t, seam_fixture == nil)

	second: Pass_Fixture
	defer pass_close(&second)
	if !pass_open(t, &second, {{"a", RUN_PLAIN}}) {return}
	testing.expect(t, seam_fixture == &second)
	testing.expect_value(t, second.claims.calls, 0)
	testing.expect(t, !second.claims.superseded)
	testing.expect_value(t, second.reads, 0)
	testing.expect_value(t, pass(&second), "")
}
