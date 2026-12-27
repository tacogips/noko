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
import "../../specialisthost/testfds"
import "base:runtime"
import "core:fmt"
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
	// Stands for a signal, and how often a claim was about to be made.
	stopping:       bool,
	held_claims:    int,
	settles:        int,
	final_renewals: int,
	// The second preparation: the job whose read fails, the job that reads
	// another payload than its preflight and how many reads there were.
	broken_preview, changed_preview: string,
	previews:       int,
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
directory :: proc(path: string, scratch: mem.Allocator) -> bool {
	name, failed := strings.clone_to_cstring(path, scratch)
	return failed == nil && posix.mkdir(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK
}

@(private = "file")
joined :: proc(a, b: string, scratch := context.temp_allocator) -> (string, bool) {
	path, failed := strings.concatenate({a, b}, scratch)
	return path, failed == nil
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
verified_root :: proc(dirs: Directories) -> (catalog.Verified_Root, bool) {
	config_stat, store_stat: posix.stat_t
	if posix.fstat(posix.FD(dirs.config), &config_stat) != .OK || posix.fstat(posix.FD(dirs.store), &store_stat) != .OK {return {}, false}
	return {store_fd = dirs.store, config_fd = dirs.config, device = u64(store_stat.st_dev), inode = u64(store_stat.st_ino), config_device = u64(config_stat.st_dev), config_inode = u64(config_stat.st_ino)}, true
}

// Publishes the three workflows. false leaves no descriptor and no writer.
@(private = "file")
open_catalog :: proc(t: ^testing.T, f: ^Pass_Fixture, open: Directory_Open, data: rawptr, scratch: mem.Allocator) -> bool {
	config_path, config_ok := joined(f.wd, "/.noko/config", scratch)
	store_path, store_ok := joined(f.wd, "/state", scratch)
	if !config_ok || !store_ok {return false}
	dirs := Directories{-1, -1}
	defer directories_close(t, &dirs)
	if !directories_open(&dirs, config_path, store_path, open, data) {return false}
	root, rooted := verified_root(dirs)
	if !rooted {return false}
	owner, opened := catalog.open(root, .Init, context.allocator)
	if opened != .None {return false}
	items := [3]catalog.Change_Item {
		{id = "plain", bytes = transmute([]u8)string(PLAIN)},
		{id = "echo", bytes = transmute([]u8)string(ECHO)},
		{id = "fails", bytes = transmute([]u8)string(FAILS)},
	}
	key: catalog.Request_ID
	key[0] = 1
	receipt, applied := catalog.apply(&owner, catalog.Caller{principal = "local", author = true}, key, catalog.Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
	if applied == .None {release_receipt(&receipt)}
	closed := catalog.close(&owner)
	return applied == .None && closed == .None
}

// lifetime: data is the fixture of the pass, borrowed for this call only.
@(private = "file")
count_delivery :: proc(data: rawptr) -> string {
	(^Pass_Fixture)(data).deliveries += 1
	return ""
}

// What a fixture is made from. The test of the setup refuses each part.
@(private = "file")
Pass_Setup :: struct {
	base:    string,
	catalog: Directory_Open, // of the two catalog directories
	data:    rawptr,
	jobs:    proc(path: string) -> i32, // of the job store
}

// jobs are task id and payload pairs. "A" holds a normal lease; supersede makes
// it stale exactly when a test says so. On failure everything that was made is
// removed and closed. The paths live in scratch until pass_close.
@(private = "file")
pass_setup :: proc(t: ^testing.T, f: ^Pass_Fixture, jobs: [][2]string, setup: Pass_Setup, scratch := context.temp_allocator) -> bool {
	done := false
	defer if !done {pass_close(f)}
	name, unnamed := strings.clone_to_cstring(setup.base, scratch)
	if unnamed != nil {return false}
	resolved: [posix.PATH_MAX]u8
	if posix.realpath(name, raw_data(resolved[:])) == nil {return false}
	template, unjoined := strings.concatenate({string(cstring(raw_data(resolved[:]))), "/specialist-pass.XXXXXX", "\x00"}, scratch)
	if unjoined != nil {return false}
	made := posix.mkdtemp(raw_data(template))
	if made == nil {return false}
	f.base = string(made)
	wd_ok, jobs_ok: bool
	f.wd, wd_ok = joined(f.base, "/wd", scratch)
	f.jobs, jobs_ok = joined(f.base, "/jobs", scratch)
	if !wd_ok || !jobs_ok {return false}
	// Parents come before their children.
	for leaf in ([4]string{"", "/.noko", "/.noko/config", "/state"}) {
		path, ok := joined(f.wd, leaf, scratch)
		if !ok || !directory(path, scratch) {return false}
	}
	if !directory(f.jobs, scratch) {return false}
	if !open_catalog(t, f, setup.catalog, setup.data, scratch) {return false}
	status: host.Status
	f.store, status = host.open_store(f.jobs, .Create, setup.jobs)
	if status != .Ok {return false}
	f.other, status = host.open_store(f.jobs, .Write, setup.jobs)
	if status != .Ok {return false}
	for job in jobs {
		_, ingested := host.ingest_mock_event(&f.store, job[0], "mock", job[0], job[1], "pass", job[0])
		if ingested != .Ok {return false}
	}
	lease, leased := host.acquire_lease(&f.store, LEASE_NAME, "A", 30)
	if leased != .Ok {return false}
	// Freshly renewed, as after the renewal of the step before.
	f.lease = {&f.store, "A", lease.generation, flowrun.darwin_now_ms(nil)}
	f.ctx = {command = &f.command, cwd = f.wd, job_root = f.jobs, specialist_test_hooks = &f.faults}
	failed: [5]runtime.Allocator_Error
	f.report.accepted, failed[0] = make([dynamic]string, context.temp_allocator)
	f.report.continuations, failed[1] = make([dynamic]string, context.temp_allocator)
	f.report.executed, failed[2] = make([dynamic]string, context.temp_allocator)
	f.report.delivered, failed[3] = make([dynamic]string, context.temp_allocator)
	f.work, failed[4] = make([dynamic]Spec_Work, context.temp_allocator)
	for error in failed {
		if error != nil {return false}
	}
	seam_fixture = f
	done = true
	return true
}

@(private = "file")
pass_open :: proc(t: ^testing.T, f: ^Pass_Fixture, jobs: [][2]string) -> bool {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	ok := pass_setup(t, f, jobs, {base, open_directory, nil, catalog_directory})
	return testing.expect(t, ok, "the pass fixture was not made")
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
	f.base = ""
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
		else {f.faults.settle = counted_settle}
		reason := pass(&f)
		if c.prefix == "" {
			testing.expect_value(t, reason, "")
		} else {
			testing.expect(t, strings.has_prefix(reason, c.prefix), reason)
		}
		testing.expect_value(t, f.deliveries, c.deliveries)
		testing.expect_value(t, f.settles, 0 if c.broken_settle else 1)
		testing.expect_value(t, len(f.report.executed), c.executed)
		expect_job(t, &f, "a", c.a, 3)
		expect_job(t, &f, "b", c.b, c.b_version)
	}
	failed_diagnostic_cut(t, false)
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

// A release that reports an error refuses a valid job, starts nothing and keeps
// no plan. The next pass with healthy releases runs it.
@(test)
specialist_pass_retries_after_a_failed_release :: proc(t: ^testing.T) {
	f: Pass_Fixture
	defer pass_close(&f)
	if !pass_open(t, &f, {{"a", RUN_PLAIN}}) {return}
	defer job_release_seam = nil
	for which in ([4]Job_Release{.Reader, .Selection, .Config_Root, .Store_Root}) {
		faults := Job_Release_Faults{fail = {which}}
		job_release_seam = &faults
		reason, fatal := spec_queued_work(&f.ctx, &f.work)
		job_release_seam = nil
		testing.expectf(t, reason == "workflow selection failed" && !fatal && len(f.work) == 0, "%v: %s %v", which, reason, fatal)
		testing.expect(t, !job_held.live)
		expect_job(t, &f, "a", "queued", 0)
	}
	testing.expect_value(t, pass(&f), "")
	expect_job(t, &f, "a", "completed", 3)
}

// Publishes another revision of the plain workflow between preflight and run.
@(private = "file")
revise_plain :: proc(t: ^testing.T, f: ^Pass_Fixture) -> bool {
	config_path, store_path: string
	config_ok, store_ok: bool
	config_path, config_ok = joined(f.wd, "/.noko/config")
	store_path, store_ok = joined(f.wd, "/state")
	if !testing.expect(t, config_ok && store_ok) {return false}
	dirs := Directories{-1, -1}
	defer directories_close(t, &dirs)
	if !testing.expect(t, directories_open(&dirs, config_path, store_path, open_directory, nil)) {return false}
	root, rooted := verified_root(dirs)
	if !testing.expect(t, rooted) {return false}
	owner, opened := catalog.open(root, .Existing, context.allocator)
	if !testing.expect_value(t, opened, catalog.Error.None) {return false}
	revised, _ := strings.replace(PLAIN, `"one"`, `"two"`, 1, context.temp_allocator)
	items := [1]catalog.Change_Item{{id = "plain", bytes = transmute([]u8)revised, expected = {authority = owner.root.authority, id = "plain", sequence = 1}}}
	key: catalog.Request_ID
	key[0] = 2
	receipt, applied := catalog.apply(&owner, catalog.Caller{principal = "local", author = true}, key, catalog.Change{intent = .Update, items = items[:], reason = "revise"}, context.allocator)
	if applied == .None {release_receipt(&receipt)}
	closed := catalog.close(&owner)
	return testing.expect(t, applied == .None && closed == .None)
}

// Q jobs keep no plan after their preflight, are prepared one at a time and
// enumerate the catalog once for each workflow, in listing order.
@(test)
specialist_pass_holds_one_plan_and_scans_once_per_workflow :: proc(t: ^testing.T) {
	ids := [8]string{"a", "b", "c", "d", "e", "f", "g", "h"}
	peaks: [2]i64
	for count, round in ([2]int{2, 8}) {
		for mixed in ([2]bool{false, true}) {
			jobs: [8][2]string
			for i in 0 ..< count {jobs[i] = {ids[i], RUN_ECHO if mixed && i % 2 == 1 else RUN_PLAIN}}
			f: Pass_Fixture
			defer pass_close(&f)
			if !pass_open(t, &f, jobs[:count]) {return}
			selections := Job_Selections{facts = make(map[string]Job_Fact, 16, context.temp_allocator)}
			f.ctx.selections = &selections
			tracking: mem.Tracking_Allocator
			mem.tracking_allocator_init(&tracking, context.allocator)
			defer mem.tracking_allocator_destroy(&tracking)
			defer f.faults.plans = {}
			f.faults.plans = mem.tracking_allocator(&tracking)
			job_scans = 0
			reason, fatal := spec_queued_work(&f.ctx, &f.work)
			testing.expect(t, reason == "" && !fatal, reason)
			testing.expect_value(t, len(tracking.allocation_map), 0)
			for item in f.work {testing.expect(t, item.prepared.plan == nil)}
			testing.expect_value(t, job_scans, 2 if mixed else 1)
			failed, broken := spec_queued_pass(&f.ctx, &f.store, &f.lease, f.work[:], &f.report)
			testing.expect(t, failed == "" && !broken, failed)
			testing.expect_value(t, job_scans, 2 if mixed else 1)
			testing.expect_value(t, len(tracking.allocation_map), 0)
			if !mixed {peaks[round] = tracking.peak_memory_allocated}
			testing.expect_value(t, len(f.report.executed), count)
			for id, i in f.report.executed {testing.expect_value(t, id, ids[i])}
		}
	}
	// Four times the jobs hold no more at once.
	testing.expect_value(t, peaks[1], peaks[0])
}

// A head that moved after the preflight refuses its job and no other.
@(test)
specialist_pass_claims_only_what_its_preflight_admitted :: proc(t: ^testing.T) {
	for skip in ([2]bool{false, true}) {
		f: Pass_Fixture
		defer pass_close(&f)
		if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"b", RUN_ECHO}}) {return}
		selections := Job_Selections{facts = make(map[string]Job_Fact, 16, context.temp_allocator)}
		f.ctx.selections = &selections
		reason, fatal := spec_queued_work(&f.ctx, &f.work)
		testing.expect(t, reason == "" && !fatal, reason)
		if !revise_plain(t, &f) {return}
		job_scans = 0
		refused, broken := spec_queued_pass(&f.ctx, &f.store, &f.lease, f.work[:], &f.report, skip)
		testing.expect_value(t, refused, CHANGED_SINCE_PREFLIGHT)
		testing.expect(t, !broken)
		// The remembered head was stale and is read again, once.
		testing.expect_value(t, job_scans, 1)
		expect_job(t, &f, "a", "queued", 0)
		expect_job(t, &f, "b", "completed" if skip else "queued", 3 if skip else 0)
		testing.expect_value(t, len(f.report.executed), 1 if skip else 0)
	}
}

// Sets the stop flag when one plan allocation, counted from one, is made. Zero
// sets it never.
// lifetime: as Plan_Memory.
@(private = "file")
Stop_Memory :: struct {
	memory:  Plan_Memory,
	stop_at: int,
	stop:    ^bool,
}

@(private = "file")
stop_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Stop_Memory)(data)
	bytes, error := plan_proc(&m.memory, mode, size, alignment, old_memory, old_size, loc)
	if m.stop_at != 0 && m.memory.calls == m.stop_at {m.stop^ = true}
	return bytes, error
}

// lifetime: dispatch_id is borrowed for this call only.
@(private = "file")
stop_under_lock :: proc(dispatch_id: string) {
	f := seam_fixture
	f.held_claims += 1
	f.stopping = true
}

// A stop that arrives after the loop looked, during the second preparation or
// under the run lock, claims nothing. A later pass completes the job once.
@(test)
specialist_pass_leaves_a_job_queued_on_a_stop_before_its_claim :: proc(t: ^testing.T) {
	for under_lock in ([2]bool{false, true}) {
		for matrix_form in ([2]bool{false, true}) {
			f: Pass_Fixture
			defer pass_close(&f)
			if !pass_open(t, &f, {{"a", RUN_PLAIN}}) {return}
			memory := Stop_Memory{stop = &f.stopping}
			mem.tracking_allocator_init(&memory.memory.tracking, context.allocator)
			memory.memory.tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
			defer mem.tracking_allocator_destroy(&memory.memory.tracking)
			// Before the allocator ends.
			defer f.faults.plans = {}
			f.faults.plans = {stop_proc, &memory}
			// What one preflight allocates, to find the second preparation.
			reason, fatal := spec_queued_work(&f.ctx, &f.work)
			testing.expect(t, reason == "" && !fatal, reason)
			preflight := memory.memory.calls
			if !testing.expect(t, preflight > 0) {return}
			if matrix_form {pass_release_work(&f)}
			memory.memory.calls = 0
			f.faults.stop = &f.stopping
			if under_lock {
				f.faults.before_claim = stop_under_lock
			} else {
				memory.stop_at = preflight + 1 if matrix_form else 1
			}
			broken: bool
			if matrix_form {
				reason = pass(&f)
			} else {
				reason, broken = spec_queued_pass(&f.ctx, &f.store, &f.lease, f.work[:], &f.report)
			}
			testing.expect_value(t, reason, "")
			testing.expect(t, !broken)
			testing.expect(t, f.stopping, "the stop was never set")
			testing.expect_value(t, f.held_claims, 1 if under_lock else 0)
			testing.expect_value(t, len(f.report.executed), 0)
			expect_job(t, &f, "a", "queued", 0)
			pass_release_work(&f)
			testing.expect_value(t, len(memory.memory.tracking.allocation_map), 0)
			testing.expect_value(t, len(memory.memory.tracking.bad_free_array), 0)

			f.stopping, memory.stop_at = false, 0
			f.faults.before_claim = nil
			testing.expect_value(t, pass(&f), "")
			testing.expect_value(t, len(f.report.executed), 1)
			expect_job(t, &f, "a", "completed", 3)
		}
	}
}

@(private = "file")
counted_settle :: proc(store: ^host.Store, limit: i64) -> (i64, host.Status) {
	seam_fixture.settles += 1
	return host.settle_cancelled(store, limit)
}

// lifetime: the ids are borrowed for this call only.
@(private = "file")
faulted_preview :: proc(store: ^host.Store, dispatch_id: string) -> (host.Dispatch_Start, host.Status) {
	f := seam_fixture
	f.previews += 1
	if dispatch_id == f.broken_preview {return {}, .Store_Failed}
	start, status := host.dispatch_preview(store, dispatch_id)
	if dispatch_id == f.changed_preview {start.payload = `{"variables":{},"workflow":"plain"}`}
	return start, status
}

// After a fatal second preparation the Matrix pass settles, renews and sends
// nothing, also when an earlier job was only skipped.
@(test)
specialist_matrix_does_nothing_after_a_fatal_job :: proc(t: ^testing.T) {
	Fault :: enum {
		Preview,
		Plan,
		Scratch,
		Preview_After_A_Skip,
	}
	for fault in Fault {
		f: Pass_Fixture
		defer pass_close(&f)
		if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"b", RUN_PLAIN}, {"c", RUN_PLAIN}}) {return}
		cancel_c(t, &f)
		memory: Plan_Memory
		mem.tracking_allocator_init(&memory.tracking, context.allocator)
		memory.tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
		defer mem.tracking_allocator_destroy(&memory.tracking)
		defer f.faults.plans = {}
		f.faults.plans = {plan_proc, &memory}
		reason, fatal := spec_queued_work(&f.ctx, &f.work)
		testing.expect(t, reason == "" && !fatal, reason)
		preflight := memory.calls
		pass_release_work(&f)
		memory.calls = 0
		f.faults.settle = counted_settle
		f.faults.preview = faulted_preview
		want := "state store failed"
		switch fault {
		case .Preview:
			f.broken_preview = "a"
		case .Plan:
			memory.fail_at, want = preflight + 1, OUT_OF_MEMORY
		case .Scratch:
			f.faults.no_scratch, want = true, OUT_OF_MEMORY
		case .Preview_After_A_Skip:
			f.changed_preview, f.broken_preview = "a", "b"
		}
		testing.expect_value(t, pass(&f), want)
		switch fault {
		case .Preview: testing.expect_value(t, f.previews, 1)
		case .Plan: testing.expect(t, memory.calls >= memory.fail_at, "the fault was not reached")
		case .Scratch: testing.expect_value(t, f.previews, 0)
		case .Preview_After_A_Skip: testing.expect_value(t, f.previews, 2)
		}
		testing.expect_value(t, f.settles, 0)
		testing.expect_value(t, f.deliveries, 0)
		testing.expect_value(t, len(f.report.executed), 0)
		expect_job(t, &f, "a", "queued", 0)
		expect_job(t, &f, "b", "queued", 0)
		expect_job(t, &f, "c", "cancel_requested", 1)
		pass_release_work(&f)
		testing.expect_value(t, len(memory.tracking.allocation_map), 0)
		testing.expect_value(t, len(memory.tracking.bad_free_array), 0)

		// Without the fault the same store is worked off, settled and sent.
		memory.fail_at = 0
		f.broken_preview, f.changed_preview, f.faults.no_scratch = "", "", false
		testing.expect_value(t, pass(&f), "")
		testing.expect_value(t, f.settles, 1)
		testing.expect_value(t, f.deliveries, 1)
		expect_job(t, &f, "a", "completed", 3)
		expect_job(t, &f, "b", "completed", 3)
	}
	failed_diagnostic_cut(t, true)
}

foreign import pass_sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign pass_sqlite {
	@(private = "file", link_name = "sqlite3_prepare_v2")
	pass_sql_prepare :: proc "c" (db: rawptr, sql: cstring, count: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private = "file", link_name = "sqlite3_step")
	pass_sql_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private = "file", link_name = "sqlite3_column_int64")
	pass_sql_int :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private = "file", link_name = "sqlite3_finalize")
	pass_sql_finalize :: proc "c" (stmt: rawptr) -> i32 ---
}

// Pending lifecycle events and final failed event, observed without delivery
// through the other coordinator's SQLite connection.
@(private = "file")
pass_outbox :: proc(t: ^testing.T, f: ^Pass_Fixture) -> [5]i64 {
	stmt: rawptr
	query :: "SELECT count(*), count(CASE WHEN task_id='a' THEN 1 END), count(CASE WHEN task_id='b' THEN 1 END), " +
	         "count(CASE WHEN task_id='c' THEN 1 END), count(CASE WHEN task_id='a' AND operation='failed' " +
	         "AND json_extract(payload,'$.version')=3 THEN 1 END) FROM specialist_outbox WHERE state='pending'"
	if !testing.expect_value(t, pass_sql_prepare(f.other.db, query, -1, &stmt, nil), 0) {return {}}
	defer testing.expect_value(t, pass_sql_finalize(stmt), 0)
	if !testing.expect_value(t, pass_sql_step(stmt), 100) {return {}}
	counts: [5]i64
	for &count, i in counts {count = pass_sql_int(stmt, i32(i))}
	testing.expect_value(t, pass_sql_step(stmt), 101)
	return counts
}

@(private = "file")
failed_diagnostic_cut :: proc(t: ^testing.T, through_matrix: bool) {
	f: Pass_Fixture
	defer pass_close(&f)
	if !pass_open(t, &f, {{"a", RUN_FAILS}, {"b", RUN_PLAIN}, {"c", RUN_PLAIN}}) {return}
	cancel_c(t, &f)
	before := pass_outbox(t, &f)
	fds, listed := testfds.take()
	if !testing.expect(t, listed) {return}
	defer testfds.destroy(&fds)

	memory: Plan_Memory
	mem.tracking_allocator_init(&memory.tracking, context.allocator)
	memory.tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&memory.tracking)
	diagnostic := Plan_Memory{fail_at = 1}
	mem.tracking_allocator_init(&diagnostic.tracking, context.allocator)
	diagnostic.tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&diagnostic.tracking)
	defer {
		pass_release_work(&f)
		f.faults = {}
	}
	f.faults.plans = {plan_proc, &memory}
	f.faults.failed_reason = {plan_proc, &diagnostic}
	f.faults.settle = counted_settle
	f.faults.before_final_renew = proc() {seam_fixture.final_renewals += 1}
	reason: string
	if through_matrix {
		reason = pass(&f)
	} else {
		preflight, fatal := spec_queued_work(&f.ctx, &f.work)
		if !testing.expect(t, preflight == "" && !fatal, preflight) {return}
		broken: bool
		reason, broken = spec_queued_pass(&f.ctx, &f.store, &f.lease, f.work[:], &f.report)
		testing.expect(t, broken, "lost diagnostic must set the fatal bit")
	}
	testing.expect(t, diagnostic.calls == 1, "the diagnostic allocation cut was reached")
	testing.expect_value(t, reason, "specialist workflow did not complete")
	testing.expect(t, f.settles == 0, "no post-pass settlement after the diagnostic cut")
	testing.expect(t, f.final_renewals == 0, "no final renewal after the diagnostic cut")
	testing.expect(t, f.deliveries == 0, "no delivery after the diagnostic cut")
	testing.expect_value(t, len(f.report.executed), 0)
	expect_job(t, &f, "a", "failed", 3)
	expect_job(t, &f, "b", "queued", 0)
	expect_job(t, &f, "c", "cancel_requested", 1)
	testing.expect_value(t, pass_outbox(t, &f), before + [5]i64{3, 3, 0, 0, 1})
	pass_release_work(&f)
	testing.expect(t, testfds.same(fds), "diagnostic cut kept a descriptor")
	testing.expect_value(t, len(memory.tracking.allocation_map), 0)
	testing.expect_value(t, len(memory.tracking.bad_free_array), 0)
	testing.expect_value(t, len(diagnostic.tracking.allocation_map), 0)
	testing.expect_value(t, len(diagnostic.tracking.bad_free_array), 0)
	f.faults.failed_reason = {}
	testing.expect_value(t, pass(&f), "")
	testing.expect_value(t, f.settles, 1)
	testing.expect_value(t, f.final_renewals, 1)
	testing.expect_value(t, f.deliveries, 1)
	expect_job(t, &f, "a", "failed", 3)
	expect_job(t, &f, "b", "completed", 3)
}

// Counts the bytes asked of an allocator, or refuses every request.
// lifetime: the test owns it and keeps backing alive while it is in a context.
@(private = "file")
Outer_Memory :: struct {
	backing:     mem.Allocator,
	bytes, hits: int,
	refuse:      bool,
}

@(private = "file")
outer_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Outer_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if m.refuse {
			m.hits += 1
			return nil, .Out_Of_Memory
		}
		m.bytes += size
	}
	return m.backing.procedure(m.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A run reads the payload several times. None of that stays with the pass: its
// scratch is as large as the largest job, whatever the number of jobs.
@(test)
specialist_pass_scratch_is_bounded_by_one_job :: proc(t: ^testing.T) {
	PADDING :: 64 * 1024
	ids := [8]string{"a", "b", "c", "d", "e", "f", "g", "h"}
	peaks: [2][2]uint
	for padding, size in ([2]int{16, PADDING}) {
		pad, padded := strings.repeat("x", padding, context.temp_allocator)
		payload, joined_up := strings.concatenate({`{"variables":{"pad":"`, pad, `"},"workflow":"plain"}`}, context.temp_allocator)
		if !testing.expect(t, padded == nil && joined_up == nil) {return}
		for count, round in ([2]int{2, 8}) {
			jobs: [8][2]string
			for i in 0 ..< count {jobs[i] = {ids[i], payload}}
			f: Pass_Fixture
			defer pass_close(&f)
			if !pass_open(t, &f, jobs[:count]) {return}
			selections := Job_Selections{facts = make(map[string]Job_Fact, 16, context.temp_allocator)}
			f.ctx.selections = &selections
			reason, fatal := spec_queued_work(&f.ctx, &f.work)
			testing.expect(t, reason == "" && !fatal, reason)
			outer := Outer_Memory{backing = context.temp_allocator}
			failed: string
			broken: bool
			{
				context.temp_allocator = {outer_proc, &outer}
				failed, broken = spec_queued_pass(&f.ctx, &f.store, &f.lease, f.work[:], &f.report)
			}
			testing.expect(t, failed == "" && !broken, failed)
			testing.expectf(t, outer.bytes < 4096, "%d jobs of %d left %d bytes", count, padding, outer.bytes)
			peaks[size][round] = spec_scratch_peak
			testing.expect_value(t, len(f.report.executed), count)
			for id, i in f.report.executed {testing.expect_value(t, id, ids[i])}
		}
		// Four times the jobs hold no more, up to the alignment of one job.
		testing.expect(t, peaks[size][1] <= peaks[size][0] + 4096, "the scratch grew with the jobs")
	}
	testing.expect(t, peaks[1][0] >= PADDING, "the run did not use the scratch")
	testing.expect(t, peaks[0][0] < peaks[1][0])

	// The text of a failed run is formed in the scratch and kept past it.
	for refuse in ([2]bool{false, true}) {
		f: Pass_Fixture
		defer pass_close(&f)
		if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"b", RUN_FAILS}, {"c", RUN_PLAIN}}) {return}
		reason, fatal := spec_queued_work(&f.ctx, &f.work)
		testing.expect(t, reason == "" && !fatal, reason)
		outer := Outer_Memory{backing = context.temp_allocator, refuse = refuse}
		failed: string
		broken: bool
		{
			context.temp_allocator = {outer_proc, &outer}
			failed, broken = spec_queued_pass(&f.ctx, &f.store, &f.lease, f.work[:], &f.report)
		}
		testing.expect_value(t, failed, OUT_OF_MEMORY if refuse else "specialist workflow did not complete: failed")
		testing.expect_value(t, broken, refuse)
		testing.expect_value(t, outer.hits, 1 if refuse else 0)
		testing.expect_value(t, len(f.report.executed), 1)
		if len(f.report.executed) == 1 {testing.expect_value(t, f.report.executed[0], "a")}
		expect_job(t, &f, "b", "failed", 3)
		expect_job(t, &f, "c", "queued", 0)
	}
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

// Refuses one allocation or growth, counted from one, of the storage that a
// seam replaces.
// lifetime: the test owns it, keeps backing alive and clears the seam before it
// ends.
@(private = "file")
Growth_Memory :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
growth_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Growth_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		m.calls += 1
		if m.calls == m.fail_at {return nil, .Out_Of_Memory}
	}
	return m.backing.procedure(m.backing.data, mode, size, alignment, old_memory, old_size, loc)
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

	// The workflow name of the second queued job alone cannot be decoded. Each
	// short name takes one allocation, so the second call is that of job c.
	name := Growth_Memory{backing = context.temp_allocator}
	defer f.faults.workflow = {}
	f.faults.workflow = {growth_proc, &name}
	names := Plan_Memory{}
	mem.tracking_allocator_init(&names.tracking, context.allocator)
	names.tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&names.tracking)
	defer f.faults.plans = {}
	f.faults.plans = {plan_proc, &names}
	for skip in ([2]bool{false, true}) {
		name.calls, name.fail_at = 0, 2
		reason, fatal := spec_queued_work(&f.ctx, &f.work, skip)
		testing.expect_value(t, name.calls, 2)
		testing.expect_value(t, reason, OUT_OF_MEMORY)
		testing.expect(t, fatal)
		testing.expect_value(t, len(f.work), 1)
		pass_release_work(&f)
		testing.expect_value(t, len(names.tracking.allocation_map), 0)
		testing.expect_value(t, len(names.tracking.bad_free_array), 0)
	}
	name.calls, name.fail_at = 0, 2
	testing.expect_value(t, pass(&f), OUT_OF_MEMORY)
	pass_release_work(&f)
	testing.expect_value(t, f.deliveries, 0)
	testing.expect_value(t, len(f.report.executed), 0)
	testing.expect_value(t, len(names.tracking.allocation_map), 0)
	expect_job(t, &f, "a", "queued", 0)
	expect_job(t, &f, "c", "queued", 0)
	// The retry decodes both names; nothing runs before the pass below.
	name.calls, name.fail_at = 0, 0
	retried, broken := spec_queued_work(&f.ctx, &f.work, true)
	testing.expect_value(t, retried, "")
	testing.expect(t, !broken)
	testing.expect_value(t, len(f.work), 2)
	pass_release_work(&f)
	testing.expect_value(t, len(names.tracking.allocation_map), 0)
	f.faults.workflow, f.faults.plans = {}, {}

	// Only a present, non-empty string names a workflow.
	Named :: struct {
		payload, fallback, workflow, reason: string,
	}
	for c in ([7]Named {
		{"null", "back", "back", ""},
		{"{}", "back", "back", ""},
		{"{}", "", "", REQUIRES_WORKFLOW},
		{`{"other":1}`, "back", "", REQUIRES_WORKFLOW},
		{`{"workflow":1}`, "back", "", REQUIRES_WORKFLOW},
		{`{"workflow":""}`, "back", "", REQUIRES_WORKFLOW},
		{`{"workflow":"w"}`, "back", "w", ""},
	}) {
		workflow, why, stopped := spec_payload_workflow(c.payload, c.fallback)
		testing.expect_value(t, workflow, c.workflow)
		testing.expect_value(t, why, c.reason)
		testing.expect(t, !stopped)
	}

	// The message of job c: every refusal of its decoding and filling is fatal,
	// also when a refused job would be skipped. Nothing is sent or started.
	body := Growth_Memory{backing = context.temp_allocator}
	defer f.faults.message = {}
	f.faults.message = {growth_proc, &body}
	refused := 0
	for fail_at in 1 ..= 256 {
		body.calls, body.fail_at = 0, fail_at
		reason, fatal := spec_queued_work(&f.ctx, &f.work, true)
		if body.calls < fail_at {
			testing.expect_value(t, reason, "")
			testing.expect_value(t, len(f.work), 2)
			pass_release_work(&f)
			break
		}
		refused += 1
		testing.expect_value(t, reason, OUT_OF_MEMORY)
		testing.expect(t, fatal)
		testing.expect_value(t, len(f.work), 1)
		pass_release_work(&f)
		body.calls = 0
		testing.expect_value(t, pass(&f), OUT_OF_MEMORY)
		pass_release_work(&f)
		testing.expect_value(t, f.deliveries, 0)
		testing.expect_value(t, len(f.report.executed), 0)
		expect_job(t, &f, "a", "queued", 0)
		expect_job(t, &f, "c", "queued", 0)
	}
	// The decoded body and the filled text at least.
	testing.expectf(t, refused >= 2, "%d refusals", refused)
	// The retry runs both jobs.
	body.calls, body.fail_at = 0, 0
	testing.expect_value(t, pass(&f), "")
	expect_job(t, &f, "a", "completed", 3)
	expect_job(t, &f, "c", "completed", 3)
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
	config, config_ok := joined(f.wd, "/.noko/config")
	store, store_ok := joined(f.wd, "/state")
	if !testing.expect(t, config_ok && store_ok) {return}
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

// Fails one digit string of a binding, counted from one.
// lifetime: the test owns it and clears the seam before it ends.
@(private = "file")
Digit_Memory :: struct {
	calls, fail_at: int,
}

@(private = "file")
digit_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Digit_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		m.calls += 1
		if m.calls == m.fail_at {return nil, .Out_Of_Memory}
	}
	inner := context.temp_allocator
	return inner.procedure(inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
digits_of :: proc(bytes: []u8) -> string {
	b := strings.builder_make(context.temp_allocator)
	for value in bytes {fmt.sbprintf(&b, "%02x", value)}
	return strings.to_string(b)
}

// The identity of the stored "plain" workflow, read through the public catalog
// without the admission under test.
@(private = "file")
stored_identity :: proc(t: ^testing.T, f: ^Pass_Fixture) -> (authority, revision, instance: string, ok: bool) {
	dirs := Directories{-1, -1}
	defer directories_close(t, &dirs)
	config_path, config_ok := joined(f.wd, "/.noko/config")
	store_path, store_ok := joined(f.wd, "/state")
	if !testing.expect(t, config_ok && store_ok) {return}
	if !testing.expect(t, directories_open(&dirs, config_path, store_path, open_directory, nil)) {return}
	root, rooted := verified_root(dirs)
	if !testing.expect(t, rooted) {return}
	caller := catalog.Caller{principal = "local", read = true, source = true}
	reader, read := catalog.open_reader(root)
	if !testing.expect_value(t, read, catalog.Error.None) {return}
	set, listed := catalog.enumerate_active(&reader, caller, context.allocator)
	key := catalog.Snapshot{id = "plain"}
	if testing.expect_value(t, listed, catalog.Error.None) {
		key.authority = set.authority
		for &entry in set.entries[:set.count] {
			if string(entry.id[:entry.id_len]) == "plain" {key.sequence = entry.sequence}
		}
		catalog.release_published(&set)
	}
	testing.expect_value(t, catalog.close(&reader), catalog.Error.None)
	owner, opened := catalog.open(root, .Existing, context.allocator)
	if !testing.expect_value(t, opened, catalog.Error.None) {return}
	facts, found := catalog.revision_facts(&owner, caller, key)
	testing.expect_value(t, catalog.close(&owner), catalog.Error.None)
	if !testing.expect_value(t, found, catalog.Error.None) {return}
	return digits_of(key.authority[:]), digits_of(facts.revision[:]), digits_of(facts.instance[:]), true
}

// Each of the three digit strings of a binding is refused alone. A submission
// writes no row, a preflight keeps the queued job and no plan, and the retry
// stores and accepts the identity of the catalog.
@(test)
specialist_binding_refuses_a_failed_encoding :: proc(t: ^testing.T) {
	f: Pass_Fixture
	defer pass_close(&f)
	if !pass_open(t, &f, {}) {return}
	config_file, named := joined(f.wd, "/specialist.json")
	if !testing.expect(t, named && os.write_entire_file(config_file, transmute([]u8)string("{}")) == nil) {return}
	submission := cli.Command{leaf = .Submit, id = "s", present = {.Workflow, .Specialist_Config}}
	submission.values[.Workflow] = "plain"
	submission.values[.Specialist_Config] = "specialist.json"
	memory: Digit_Memory
	defer job_hex_allocator = {}
	job_hex_allocator = {digit_proc, &memory}
	for fail_at in 1 ..= 3 {
		memory = {fail_at = fail_at}
		testing.expect_value(t, job_submit(&submission, f.wd, f.jobs), 1)
		testing.expect_value(t, memory.calls, 3)
		_, status := host.task_read(&f.other, "s")
		testing.expect_value(t, status, host.Status.Not_Found)
	}
	memory = {}
	if !testing.expect_value(t, job_submit(&submission, f.wd, f.jobs), 0) {return}
	testing.expect_value(t, memory.calls, 3)

	plans: Plan_Memory
	mem.tracking_allocator_init(&plans.tracking, context.allocator)
	plans.tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&plans.tracking)
	defer f.faults.plans = {}
	f.faults.plans = {plan_proc, &plans}
	for fail_at in 1 ..= 3 {
		memory = {fail_at = fail_at}
		reason, fatal := spec_queued_work(&f.ctx, &f.work)
		testing.expect_value(t, reason, "out of memory")
		testing.expect(t, fatal)
		testing.expect_value(t, len(f.work), 0)
		testing.expect_value(t, len(f.report.executed), 0)
		testing.expect_value(t, len(plans.tracking.allocation_map), 0)
		testing.expect_value(t, len(plans.tracking.bad_free_array), 0)
		expect_job(t, &f, "s", "queued", 0)
	}
	memory = {}
	reason, fatal := spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, "")
	testing.expect(t, !fatal)
	testing.expect_value(t, len(f.work), 1)
	pass_release_work(&f)
	testing.expect_value(t, len(plans.tracking.allocation_map), 0)

	authority, revision, instance, known := stored_identity(t, &f)
	if !known {return}
	ids, listed := host.list_dispatchable(&f.other)
	if !testing.expect_value(t, listed, host.Status.Ok) || !testing.expect_value(t, len(ids), 1) {return}
	start, previewed := host.dispatch_preview(&f.other, ids[0])
	testing.expect_value(t, previewed, host.Status.Ok)
	testing.expect(t, start.has_binding)
	testing.expect_value(t, start.binding.authority, authority)
	testing.expect_value(t, start.binding.revision, revision)
	testing.expect_value(t, start.binding.instance, instance)

	// The stored request: each refused growth writes no task and so no
	// continuation or binding. The same id then stores the exact request once.
	long_file, long_named := joined(f.wd, "/long.json")
	text := "line\n\"q\"\\ 0123456789012345678901234567890123456789012345678901234567890123456789"
	if !testing.expect(t, long_named && os.write_entire_file(long_file, transmute([]u8)text) == nil) {return}
	long := cli.Command{leaf = .Submit, id = "p", present = {.Workflow, .Specialist_Config, .Variables}}
	long.values[.Workflow] = "plain"
	long.values[.Specialist_Config] = "long.json"
	long.values[.Variables] = `{ "b" : "0123456789012345678901234567890123456789", "a" : "\"\n" }`
	want := `{"specialistConfig":"line\n\"q\"\\ 0123456789012345678901234567890123456789012345678901234567890123456789","variables":{"a":"\"\n","b":"0123456789012345678901234567890123456789"},"workflow":"plain"}`
	growth := Growth_Memory{backing = context.temp_allocator}
	defer job_probe_seam = {}
	job_probe_seam = {scratch = {growth_proc, &growth}}
	refused := 0
	for fail_at in 1 ..= 256 {
		growth.calls, growth.fail_at = 0, fail_at
		code := job_submit(&long, f.wd, f.jobs)
		if growth.calls < fail_at {
			testing.expect_value(t, code, 0)
			break
		}
		refused += 1
		testing.expect_value(t, code, 1)
		_, status := host.task_read(&f.other, "p")
		testing.expect_value(t, status, host.Status.Not_Found)
		pending, read := host.list_dispatchable(&f.other)
		testing.expect_value(t, read, host.Status.Ok)
		testing.expect_value(t, len(pending), 1)
	}
	testing.expectf(t, refused >= 8, "%d refusals", refused)
	job_probe_seam = {}
	testing.expect_value(t, job_submit(&long, f.wd, f.jobs), 0)
	both, again := host.list_dispatchable(&f.other)
	if !testing.expect_value(t, again, host.Status.Ok) || !testing.expect_value(t, len(both), 2) {return}
	stored := 0
	for id in both {
		queued, read := host.dispatch_preview(&f.other, id)
		testing.expect_value(t, read, host.Status.Ok)
		if queued.payload == want {stored += 1}
	}
	testing.expect_value(t, stored, 1)

	encoding_refusals_open_no_store(t, &f, long, want)
	reply_refusals_send_nothing(t, &f, long)
}

// Refuses each growth of the stored request alone. The job root is fresh, and a
// refused encoding never opens a store in it, so no task, continuation or
// binding can exist. The same id is then stored once and reused.
@(private = "file")
encoding_refusals_open_no_store :: proc(t: ^testing.T, f: ^Pass_Fixture, submission: cli.Command, want: string) {
	fresh, named := joined(f.base, "/fresh")
	if !testing.expect(t, named) {return}
	command := submission
	growth := Growth_Memory{backing = context.temp_allocator}
	defer job_probe_seam = {}
	job_probe_seam = {request = {growth_proc, &growth}}
	refused := 0
	for fail_at in 1 ..= 256 {
		growth.calls, growth.fail_at = 0, fail_at
		code := job_submit(&command, f.wd, fresh)
		if growth.calls < fail_at {
			testing.expect_value(t, code, 0)
			break
		}
		refused += 1
		testing.expect_value(t, code, 1)
		absent, status := host.open_store(fresh, .Read, catalog_directory)
		testing.expect_value(t, status, host.Status.Absent)
		host.close_store(&absent)
	}
	// Zero means that the request is no longer encoded through this allocator.
	testing.expectf(t, refused >= 3, "%d refusals", refused)
	job_probe_seam = {}
	testing.expect_value(t, job_submit(&command, f.wd, fresh), 0)
	store, status := host.open_store(fresh, .Read, catalog_directory)
	if !testing.expect_value(t, status, host.Status.Ok) {return}
	defer host.close_store(&store)
	ids, listed := host.list_dispatchable(&store)
	if !testing.expect_value(t, listed, host.Status.Ok) || !testing.expect_value(t, len(ids), 1) {return}
	queued, read := host.dispatch_preview(&store, ids[0])
	testing.expect_value(t, read, host.Status.Ok)
	testing.expect_value(t, queued.payload, want)
	testing.expect(t, queued.has_binding)
}

// Refuses each growth of the reply, which comes after the commit. Nothing
// partial is sent, and the same id then reports the one stored job.
@(private = "file")
reply_refusals_send_nothing :: proc(t: ^testing.T, f: ^Pass_Fixture, submission: cli.Command) {
	PADDING :: "0123456789012345678901234567890123456789012345678901234567890123456789"
	sent := strings.builder_make(context.temp_allocator)
	defer job_reply_sent = nil
	job_reply_sent = &sent
	growth := Growth_Memory{backing = context.temp_allocator}
	defer job_probe_seam = {}
	refused := 0
	for fail_at in 1 ..= 256 {
		command := submission
		command.id = fmt.tprintf("r%d\"\\\n%s", fail_at, PADDING)
		reply := fmt.tprintf(`{{"created":true,"state":"queued","taskId":"r%d\"\\\n%s"}}` + "\n", fail_at, PADDING)
		before, listed := host.list_dispatchable(&f.other)
		testing.expect_value(t, listed, host.Status.Ok)
		count := len(before)
		strings.builder_reset(&sent)
		job_probe_seam = {reply = {growth_proc, &growth}}
		growth.calls, growth.fail_at = 0, fail_at
		code := job_submit(&command, f.wd, f.jobs)
		if growth.calls < fail_at {
			testing.expect_value(t, code, 0)
			testing.expect_value(t, strings.to_string(sent), reply)
			break
		}
		refused += 1
		testing.expect_value(t, code, 1)
		testing.expect_value(t, strings.to_string(sent), "")
		job_probe_seam = {}
		testing.expect_value(t, job_submit(&command, f.wd, f.jobs), 0)
		again := fmt.tprintf(`{{"created":false,"state":"queued","taskId":"r%d\"\\\n%s"}}` + "\n", fail_at, PADDING)
		testing.expect_value(t, strings.to_string(sent), again)
		after, relisted := host.list_dispatchable(&f.other)
		testing.expect_value(t, relisted, host.Status.Ok)
		testing.expect_value(t, len(after), count + 1)
	}
	testing.expectf(t, refused >= 3, "%d refusals", refused)
}

// The path whose stat fails with EIO.
// lifetime: the test that sets it owns the text and clears it before it ends.
@(private = "file", thread_local)
broken_path: string

@(private = "file")
broken_stat :: proc(path: cstring, st: ^posix.stat_t) -> posix.Errno {
	if string(path) == broken_path {return .EIO}
	return job_stat(path, st)
}

@(private = "file", thread_local)
broken_resolve_code: posix.Errno

@(private = "file")
broken_resolve :: proc(path: cstring, resolved: ^[posix.PATH_MAX]u8) -> posix.Errno {
	if string(path) == broken_path {return broken_resolve_code}
	return job_resolve(path, resolved)
}

// The service stops on a job whose preflight proved nothing, and holds one that
// is refused. Neither starts it.
@(private = "file")
expect_service_job :: proc(t: ^testing.T, f: ^Pass_Fixture, held, stop: string, loc := #caller_location) {
	ids, listed := host.list_dispatchable(&f.other)
	if !testing.expect_value(t, listed, host.Status.Ok, loc = loc) || !testing.expect_value(t, len(ids), 2, loc = loc) {return}
	waits, stops := spec_service_job(&f.ctx, &f.store, &f.lease, ids[0])
	testing.expect_value(t, waits, held, loc = loc)
	testing.expect_value(t, stops, stop, loc = loc)
	expect_jobs_waiting(t, f, loc = loc)
}

// An explicit offline grant for two plain jobs: no node of them asks an agent,
// and its files are apart from every work tree. A refused copy of a grant path
// or a failed look at one ends the preflight; a proven bad one refuses the job.
@(test)
specialist_preflight_stops_on_an_unproven_grant :: proc(t: ^testing.T) {
	UNSAFE :: "unsafe launch grant path"
	f: Pass_Fixture
	defer pass_close(&f)
	if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"b", RUN_PLAIN}}) {return}
	granted, granted_ok := joined(f.base, "/grant")
	executable, executable_ok := joined(f.base, "/grant/agent")
	home, home_ok := joined(f.base, "/grant/home")
	if !testing.expect(t, granted_ok && executable_ok && home_ok) {return}
	if !testing.expect(t, directory(granted, context.temp_allocator) && directory(home, context.temp_allocator)) {return}
	if !testing.expect(t, os.write_entire_file(executable, transmute([]u8)string("never run")) == nil) {return}
	agent_name, named := strings.clone_to_cstring(executable, context.temp_allocator)
	home_name, homed := strings.clone_to_cstring(home, context.temp_allocator)
	if !testing.expect(t, named == nil && homed == nil) {return}
	if !testing.expect(t, posix.chmod(agent_name, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	before, listed := testfds.take()
	if !testing.expect(t, listed, "the open descriptors were not listed") {return}
	defer testfds.destroy(&before)
	defer job_probe_seam = {}
	defer broken_path = ""
	plans: Plan_Memory
	mem.tracking_allocator_init(&plans.tracking, context.allocator)
	plans.tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&plans.tracking)
	// Before the allocator ends; the plans are released by then.
	defer f.faults.plans = {}
	before_end := false
	// Runs after the release below and before the two defers above. It looks at
	// what the last preflight left when the test ends with a plan still held.
	defer if before_end {
		testing.expect_value(t, len(plans.tracking.allocation_map), 0)
		testing.expect_value(t, len(plans.tracking.bad_free_array), 0)
		expect_jobs_waiting(t, &f)
		testing.expect(t, testfds.same(before), "a grant check kept a descriptor")
	}
	f.faults.plans = {plan_proc, &plans}
	// This test owns the tracker until the last plan is released, so every
	// return releases them before the hook is cleared and the tracker ends.
	// pass_close, which runs later, then finds no work.
	defer pass_release_work(&f)

	// The allocations of a preflight without a grant, to tell the grant's apart.
	memory: Digit_Memory
	job_probe_seam = {scratch = {digit_proc, &memory}}
	reason, fatal := spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, "")
	pass_release_work(&f)
	plain := memory.calls

	f.command.route = .Claude
	f.command.values[.Claude] = executable
	f.command.values[.Home] = home
	f.command.values[.Model] = "synthetic-model"
	memory = {}
	reason, fatal = spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, "")
	testing.expect(t, !fatal)
	if !testing.expect_value(t, len(f.work), 2) {return}
	// What job a was admitted as, for the partial list of the last fault.
	healthy_pin := f.work[0].prepared.pin
	pass_release_work(&f)
	total := memory.calls
	// Two equal jobs; the grant is checked after the catalog of each.
	if !testing.expect(t, plain > 0 && total > plain && plain % 2 == 0 && total % 2 == 0) {return}
	for job in 0 ..< 2 {
		for fail_at in job * total / 2 + plain / 2 + 1 ..= (job + 1) * total / 2 {
			for skip in ([2]bool{false, true}) {
				memory = {fail_at = fail_at}
				reason, fatal = spec_queued_work(&f.ctx, &f.work, skip)
				testing.expect_value(t, reason, OUT_OF_MEMORY)
				testing.expect(t, fatal)
				testing.expect_value(t, len(f.work), job)
				pass_release_work(&f)
				testing.expect_value(t, len(plans.tracking.allocation_map), 0)
				testing.expect_value(t, len(plans.tracking.bad_free_array), 0)
			}
		}
		memory = {fail_at = job * total / 2 + plain / 2 + 1}
		testing.expect_value(t, pass(&f), OUT_OF_MEMORY)
		pass_release_work(&f)
		expect_jobs_waiting(t, &f)
	}
	memory = {fail_at = plain / 2 + 1}
	expect_service_job(t, &f, "", OUT_OF_MEMORY)
	job_probe_seam = {}

	// A look at either grant path that fails for no proven reason.
	Failure :: struct {
		seam:   Job_Probe,
		code:   posix.Errno,
		reason: string,
	}
	for c in ([4]Failure {
		{{stat = broken_stat}, .EIO, GRANT_UNKNOWN},
		{{resolve = broken_resolve}, .EIO, GRANT_UNKNOWN},
		{{resolve = broken_resolve}, .EACCES, GRANT_UNKNOWN},
		{{resolve = broken_resolve}, .ENOMEM, OUT_OF_MEMORY},
	}) {
		for broken in ([2]string{executable, home}) {
			job_probe_seam, broken_path, broken_resolve_code = c.seam, broken, c.code
			for skip in ([2]bool{false, true}) {
				reason, fatal = spec_queued_work(&f.ctx, &f.work, skip)
				testing.expect_value(t, reason, c.reason)
				testing.expect(t, fatal)
				expect_jobs_waiting(t, &f)
			}
			testing.expect_value(t, pass(&f), c.reason)
			expect_jobs_waiting(t, &f)
			expect_service_job(t, &f, "", c.reason)
		}
	}

	// A missing file and a home that others may read are proven refusals.
	job_probe_seam, broken_path, broken_resolve_code = {resolve = broken_resolve}, executable, .ENOENT
	reason, fatal = spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, UNSAFE)
	testing.expect(t, !fatal)
	job_probe_seam, broken_path = {}, ""
	if !testing.expect(t, posix.chmod(home_name, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}) == .OK) {return}
	reason, fatal = spec_queued_work(&f.ctx, &f.work, true)
	testing.expect_value(t, reason, UNSAFE)
	testing.expect(t, !fatal)
	expect_jobs_waiting(t, &f)
	expect_service_job(t, &f, UNSAFE, "")
	testing.expect(t, posix.chmod(home_name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)

	reason, fatal = spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, "")
	testing.expect(t, !fatal)
	testing.expect_value(t, len(f.work), 2)
	pass_release_work(&f)
	testing.expect_value(t, len(plans.tracking.allocation_map), 0)
	testing.expect_value(t, len(plans.tracking.bad_free_array), 0)
	testing.expect(t, testfds.same(before), "a grant check kept a descriptor")

	// The first grant allocation of job b fails: job a stays in the list with
	// its pin alone, because a queued preflight releases every plan.
	memory = {fail_at = total / 2 + plain / 2 + 1}
	job_probe_seam = {scratch = {digit_proc, &memory}}
	reason, fatal = spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, OUT_OF_MEMORY)
	testing.expect(t, fatal)
	testing.expect(t, memory.calls >= memory.fail_at, "the fault was not reached")
	if testing.expect_value(t, len(f.work), 1) {
		testing.expect_value(t, f.work[0].dispatch_id, "a")
		testing.expect(t, f.work[0].prepared.pin == healthy_pin, "job a lost its pin")
		testing.expect(t, f.work[0].prepared.plan == nil, "a queued preflight kept a plan")
	}
	testing.expect_value(t, len(plans.tracking.allocation_map), 0)
	testing.expect_value(t, len(plans.tracking.bad_free_array), 0)
	before_end = true
}

@(private = "file")
expect_jobs_waiting :: proc(t: ^testing.T, f: ^Pass_Fixture, loc := #caller_location) {
	testing.expect_value(t, len(f.work), 0, loc = loc)
	testing.expect_value(t, f.deliveries, 0, loc = loc)
	testing.expect_value(t, len(f.report.executed), 0, loc = loc)
	expect_job(t, f, "a", "queued", 0, loc = loc)
	expect_job(t, f, "b", "queued", 0, loc = loc)
}

// A catalog root that reaches the job root only through a link overlaps it. When
// the stat of that one component fails, or any allocation of the path checks
// fails, nothing is submitted, run or skipped. A missing component is no doubt.
@(test)
specialist_preflight_stops_on_an_unproven_path :: proc(t: ^testing.T) {
	f: Pass_Fixture
	defer pass_close(&f)
	if !pass_open(t, &f, {{"a", RUN_PLAIN}, {"b", RUN_PLAIN}}) {return}
	alias, alias_ok := joined(f.base, "/alias")
	aliased, aliased_ok := joined(f.base, "/alias/missing")
	absent, absent_ok := joined(f.base, "/absent/missing")
	config_file, named := joined(f.wd, "/specialist.json")
	if !testing.expect(t, alias_ok && aliased_ok && absent_ok && named) {return}
	link, cloned := strings.clone_to_cstring(alias, context.temp_allocator)
	target, retargeted := strings.clone_to_cstring(f.jobs, context.temp_allocator)
	if !testing.expect(t, cloned == nil && retargeted == nil && posix.symlink(target, link) == .OK) {return}
	defer _ = posix.unlink(link)
	if !testing.expect(t, os.write_entire_file(config_file, transmute([]u8)string("{}")) == nil) {return}
	before, listed := testfds.take()
	if !testing.expect(t, listed, "the open descriptors were not listed") {return}
	defer testfds.destroy(&before)
	defer job_probe_seam = {}
	defer broken_path = ""

	testing.expect_value(t, job_roots_apart(absent, f.jobs), Job_Apart.Apart)
	testing.expect_value(t, job_roots_apart(aliased, f.jobs), Job_Apart.Overlaps)
	job_probe_seam.stat = broken_stat
	for broken in ([2]string{alias, f.jobs}) {
		broken_path = broken
		testing.expect_value(t, job_roots_apart(aliased, f.jobs), Job_Apart.Unknown)
	}

	submission := cli.Command{leaf = .Submit, id = "s", present = {.Workflow, .Specialist_Config, .Catalog_Root}}
	submission.values[.Workflow] = "plain"
	submission.values[.Specialist_Config] = "specialist.json"
	submission.values[.Catalog_Root] = aliased
	f.command.present = {.Catalog_Root}
	f.command.values[.Catalog_Root] = aliased
	broken_path = alias
	for skip in ([2]bool{false, true}) {
		reason, fatal := spec_queued_work(&f.ctx, &f.work, skip)
		testing.expect_value(t, reason, ROOTS_UNKNOWN)
		testing.expect(t, fatal)
		expect_jobs_waiting(t, &f)
	}
	testing.expect_value(t, pass(&f), ROOTS_UNKNOWN)
	testing.expect_value(t, job_submit(&submission, f.wd, f.jobs), 1)
	// Without the failure the overlap is a plain refusal of the job.
	broken_path = ""
	reason, fatal := spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, "state root overlaps the workflow catalog")
	testing.expect(t, !fatal)
	testing.expect_value(t, job_submit(&submission, f.wd, f.jobs), 1)
	expect_jobs_waiting(t, &f)
	_, unsubmitted := host.task_read(&f.other, "s")
	testing.expect_value(t, unsubmitted, host.Status.Not_Found)

	// Disjoint roots again. Every allocation of the preflight is refused once; two
	// equal jobs take the same number.
	f.command.present = {}
	submission.present -= {.Catalog_Root}
	memory: Digit_Memory
	job_probe_seam = {scratch = {digit_proc, &memory}}
	reason, fatal = spec_queued_work(&f.ctx, &f.work)
	testing.expect_value(t, reason, "")
	testing.expect_value(t, len(f.work), 2)
	pass_release_work(&f)
	total := memory.calls
	if !testing.expect(t, total > 0 && total % 2 == 0) {return}
	for fail_at in 1 ..= total {
		memory = {fail_at = fail_at}
		reason, fatal = spec_queued_work(&f.ctx, &f.work, true)
		testing.expect_value(t, reason, OUT_OF_MEMORY)
		testing.expect(t, fatal)
		testing.expect_value(t, len(f.work), 0 if fail_at <= total / 2 else 1)
		pass_release_work(&f)
		expect_jobs_waiting(t, &f)
	}
	// The same for a submission: it writes its row only when nothing was refused.
	refused := 0
	for fail_at in 1 ..= 256 {
		memory = {fail_at = fail_at}
		code := job_submit(&submission, f.wd, f.jobs)
		if memory.calls < fail_at {
			testing.expect_value(t, code, 0)
			break
		}
		refused += 1
		testing.expect_value(t, code, 1)
		_, status := host.task_read(&f.other, "s")
		testing.expect_value(t, status, host.Status.Not_Found)
	}
	// Three of each of the three paths and two of the config file at least.
	testing.expectf(t, refused >= 11, "%d refusals", refused)
	_, submitted := host.task_read(&f.other, "s")
	testing.expect_value(t, submitted, host.Status.Ok)
	testing.expect(t, testfds.same(before), "a path check kept a descriptor")
}

@(private = "file")
refuse_jobs :: proc(path: string) -> i32 {
	return -1
}

// Every allocation of the paths, the resolution, the new directory, both catalog
// directories and the job store are refused in turn. Nothing stays in the base
// and no descriptor stays open, and the next setup succeeds.
@(test)
specialist_pass_setup_unwinds_every_boundary :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the paths
	outer: Pass_Fixture
	defer pass_close(&outer)
	if !pass_open(t, &outer, {}) {return}
	base, named := joined(outer.base, "/inner")
	if !testing.expect(t, named) {return}
	name, cloned := strings.clone_to_cstring(base, context.temp_allocator)
	if !testing.expect(t, cloned == nil && directory(base, context.temp_allocator)) {return}
	before, listed := testfds.take()
	if !testing.expect(t, listed, "the open descriptors were not listed") {return}
	defer testfds.destroy(&before)
	f: Pass_Fixture
	good := Pass_Setup{base, open_directory, nil, catalog_directory}

	refused := 0
	for fail_at in 1 ..= 64 {
		memory := Digit_Memory{fail_at = fail_at}
		made := pass_setup(t, &f, {}, good, {digit_proc, &memory})
		if memory.calls < fail_at {
			testing.expect(t, made)
			pass_close(&f)
			break
		}
		refused += 1
		testing.expect(t, !made)
		testing.expect_value(t, f.base, "")
	}
	// The base, the template, the two roots, four directories with their paths,
	// the job directory and the two catalog paths.
	testing.expectf(t, refused >= 13, "%d refusals", refused)

	bad := good
	for missing in ([2]string{"/nonexistent-noko-pass", "/dev/null"}) {
		bad.base = missing
		testing.expect(t, !pass_setup(t, &f, {}, bad))
	}
	for fail_at in 1 ..= 2 {
		fake := Fake_Open{fail_at = fail_at, first = -1}
		bad = good
		bad.catalog, bad.data = fake_open, &fake
		testing.expect(t, !pass_setup(t, &f, {}, bad))
		testing.expect_value(t, fake.calls, fail_at)
	}
	bad = good
	bad.jobs = refuse_jobs
	testing.expect(t, !pass_setup(t, &f, {}, bad))
	testing.expect_value(t, f.base, "")
	testing.expect(t, f.store.db == nil && f.other.db == nil)
	testing.expect(t, testfds.same(before), "a failed setup kept a descriptor")
	// rmdir takes only an empty directory.
	testing.expect_value(t, posix.rmdir(name), posix.result.OK)
}
