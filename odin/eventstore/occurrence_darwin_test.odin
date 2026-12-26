#+test
#+build darwin
package eventstore

// Native tests of the one-shot occurrence operation over real private
// directories below EVENTSTORE_TEST_ROOT, with the pinned SQLite. Every event
// is synthetic. The tests never read a clock. The zone tests use the platform
// zone list and fail closed when it is missing.

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../occurrence"
import policy "./policy"

@(private = "file")
oc_count: int
@(private = "file")
oc_files: int

@(private = "file")
oc_fresh :: proc(t: ^testing.T, instance := "local") -> string {
	testing.expect(t, TEST_ROOT != "", "EVENTSTORE_TEST_ROOT must name a private absolute directory")
	oc_count += 1
	path := fmt.tprintf("%s/occ%d", TEST_ROOT, oc_count)
	made := ev_mkdirat(-2, strings.clone_to_cstring(path, context.temp_allocator), 0o700)
	testing.expect_value(t, made, 0)
	testing.expect_value(t, store_init(path, instance), Error.None)
	return path
}

@(private = "file")
oc_req :: proc(observed: string, position: i64, accept := false, routine := "report") -> Occurrence_Request {
	return Occurrence_Request{instance = "local", routine = routine, observed = observed, zone = "UTC", every = "5m", position = position, accept = accept}
}

@(private = "file")
oc_db_bytes :: proc(root: string) -> string {
	fd, _, res := walk_dir(root)
	if res != .Ok {
		return ""
	}
	defer ev_close(fd)
	file, _ := open_leaf(fd, DB_LEAF, O_RDONLY)
	if file < 0 {
		return ""
	}
	defer ev_close(file)
	buf := make([]u8, 1 << 20, context.temp_allocator)
	n, _, _ := read_all(file, buf)
	return string(buf[:n])
}

@(private = "file")
oc_envelope :: proc(source, event: string, position: int, payload: string) -> []u8 {
	text := fmt.tprintf("noko-event 1\ninstance local\nsource %s\nevent %s\ncursor %d\nlength %d\n%s", source, event, position, len(payload), payload)
	return transmute([]u8)text
}

// Writes one envelope below the private inbox of the store.
@(private = "file")
oc_inbox :: proc(root, name: string, data: []u8) -> bool {
	fd, _, res := walk_dir(fmt.tprintf("%s/inbox", root))
	if res != .Ok {
		return false
	}
	defer ev_close(fd)
	file, made := create_leaf(fd, name)
	if !made {
		return false
	}
	defer ev_close(file)
	ev_fchmod(file, 0o600)
	return write_all(file, data)
}

@(private = "file")
oc_sink_count :: proc(root: string) -> int {
	fd, _, res := walk_dir(fmt.tprintf("%s/sink", root))
	if res != .Ok {
		return -1
	}
	defer ev_close(fd)
	dup := posix.dup(posix.FD(fd))
	dir := posix.fdopendir(dup)
	if dir == nil {
		return -1
	}
	defer _ = posix.closedir(dir)
	posix.rewinddir(dir)
	n := 0
	for {
		item := posix.readdir(dir)
		if item == nil {
			break
		}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf != "." && leaf != ".." {
			n += 1
		}
	}
	return n
}

@(private = "file")
oc_deliver_ack :: proc(t: ^testing.T, root, source, event: string, position: i64, token: string) {
	req := Authority_Request {
		ident    = Ident{instance = "local", source = source, event = event},
		position = position,
		token    = token,
	}
	d, derr := deliver(root, req)
	defer snapshot_destroy(&d)
	testing.expect_value(t, derr, Error.None)
	a, aerr := ack(root, req)
	defer snapshot_destroy(&a)
	testing.expect_value(t, aerr, Error.None)
}

@(test)
preview_reads_only_and_accept_commits_one_pending_row :: proc(t: ^testing.T) {
	root := oc_fresh(t)
	before := strings.clone(oc_db_bytes(root), context.temp_allocator)
	res, err := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1))
	defer occurrence_result_destroy(&res)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, res.verdict, Occurrence_Verdict.New)
	testing.expect(t, !res.accepted)
	testing.expect_value(t, occurrence_source(&res), "routine.report")
	testing.expect_value(t, occurrence_event(&res), "at.20240229T120000Z")
	testing.expect_value(t, res.evaluation.decision, occurrence.Decision.Start)
	testing.expect_value(t, oc_db_bytes(root), before)
	_, rerr := replay(root, Ident{instance = "local", source = "routine.report", event = "at.20240229T120000Z"})
	testing.expect_value(t, rerr, Error.Unknown_Event)

	acc, aerr := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true))
	defer occurrence_result_destroy(&acc)
	testing.expect_value(t, aerr, Error.None)
	testing.expect(t, acc.accepted)
	testing.expect(t, acc.snapshot.found && !acc.snapshot.duplicate)
	testing.expect(t, policy.valid_token(acc.snapshot.token))
	testing.expect_value(t, acc.snapshot.phase, Phase.Pending)
	testing.expect_value(t, acc.snapshot.committed, i64(0))
	testing.expect_value(t, acc.snapshot.position, i64(1))

	// A repeat after a lost reply returns the same token and delivers nothing.
	again, gerr := occurrence_run(root, oc_req("2024-02-29T12:00:30Z", 1, true))
	defer occurrence_result_destroy(&again)
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, again.verdict, Occurrence_Verdict.Duplicate)
	testing.expect(t, !again.accepted && again.snapshot.duplicate)
	testing.expect_value(t, again.snapshot.token, acc.snapshot.token)
	preview, perr := occurrence_run(root, oc_req("2024-02-29T12:00:30Z", 1))
	defer occurrence_result_destroy(&preview)
	testing.expect_value(t, perr, Error.None)
	testing.expect_value(t, preview.verdict, Occurrence_Verdict.Duplicate)
	testing.expect_value(t, oc_sink_count(root), 0)

	// The stored event replays with its normalized payload. It is never published here.
	snap, serr := replay(root, Ident{instance = "local", source = "routine.report", event = "at.20240229T120000Z"})
	defer snapshot_destroy(&snap)
	testing.expect_value(t, serr, Error.None)
	testing.expect(t, strings.has_prefix(string(snap.payload), occurrence.PAYLOAD_MAGIC))
	testing.expect_value(t, snap.token, acc.snapshot.token)
}

@(test)
no_match_stale_and_skipped_write_nothing :: proc(t: ^testing.T) {
	root := oc_fresh(t)
	before := strings.clone(oc_db_bytes(root), context.temp_allocator)
	none := oc_req("2024-02-29T12:00:01Z", 1, true)
	none.every, none.cron = "", "0 0 0 31 2 *"
	res, err := occurrence_run(root, none)
	defer occurrence_result_destroy(&res)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, res.verdict, Occurrence_Verdict.No_Match)

	stale := oc_req("2024-02-29T13:00:00.000000001Z", 1, true)
	stale.every, stale.cron = "", "0 0 12 * * *"
	s2, e2 := occurrence_run(root, stale)
	defer occurrence_result_destroy(&s2)
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, s2.verdict, Occurrence_Verdict.Stale)
	stale.observed = "2024-02-29T13:00:00Z"
	s3, e3 := occurrence_run(root, stale)
	defer occurrence_result_destroy(&s3)
	testing.expect_value(t, e3, Error.None)
	testing.expect_value(t, s3.verdict, Occurrence_Verdict.New)
	testing.expect_value(t, s3.evaluation.age, i64(3600))
	testing.expect(t, s3.accepted)

	// Busy with the default skip policy writes nothing for a fresh key.
	busy := oc_req("2024-02-29T12:00:01Z", 1, true, "other")
	busy.counts = {1, 0}
	s4, e4 := occurrence_run(root, busy)
	defer occurrence_result_destroy(&s4)
	testing.expect_value(t, e4, Error.None)
	testing.expect_value(t, s4.verdict, Occurrence_Verdict.Skipped)
	_, rerr := replay(root, Ident{instance = "local", source = "routine.other", event = "at.20240229T120000Z"})
	testing.expect_value(t, rerr, Error.Unknown_Event)

	// A full queue is a refusal and writes nothing.
	full := oc_req("2024-02-29T12:00:01Z", 1, true, "other")
	full.binding = occurrence.Layer {
		policy = "queue",
	}
	full.counts = {1, 1}
	s5, e5 := occurrence_run(root, full)
	defer occurrence_result_destroy(&s5)
	testing.expect_value(t, e5, Error.Full)
	_, rerr2 := replay(root, Ident{instance = "local", source = "routine.other", event = "at.20240229T120000Z"})
	testing.expect_value(t, rerr2, Error.Unknown_Event)
	_ = before
}

@(test)
changed_request_conflicts_even_when_the_new_decision_would_skip :: proc(t: ^testing.T) {
	root := oc_fresh(t)
	first, e1 := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true))
	defer occurrence_result_destroy(&first)
	testing.expect_value(t, e1, Error.None)
	busy := oc_req("2024-02-29T12:00:01Z", 1, true)
	busy.counts = {1, 0}
	r2, e2 := occurrence_run(root, busy)
	defer occurrence_result_destroy(&r2)
	testing.expect_value(t, e2, Error.Conflict)
	moved := oc_req("2024-02-29T12:00:01Z", 2, true)
	r3, e3 := occurrence_run(root, moved)
	defer occurrence_result_destroy(&r3)
	testing.expect_value(t, e3, Error.Conflict)
	// A different second may not take the occupied position.
	other := oc_req("2024-02-29T12:05:01Z", 1, true)
	r4, e4 := occurrence_run(root, other)
	defer occurrence_result_destroy(&r4)
	testing.expect_value(t, e4, Error.Conflict)
}

@(test)
overlap_gap_rollback_and_retry_after_ack :: proc(t: ^testing.T) {
	root := oc_fresh(t)
	first, e1 := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true))
	defer occurrence_result_destroy(&first)
	testing.expect_value(t, e1, Error.None)
	// A later tick while one is pending overlaps.
	r2, e2 := occurrence_run(root, oc_req("2024-02-29T12:05:01Z", 2, true))
	defer occurrence_result_destroy(&r2)
	testing.expect_value(t, e2, Error.Overlap)
	oc_deliver_ack(t, root, "routine.report", "at.20240229T120000Z", 1, first.snapshot.token)
	// A hole in the cursor is a gap.
	r3, e3 := occurrence_run(root, oc_req("2024-02-29T12:05:01Z", 3, true))
	defer occurrence_result_destroy(&r3)
	testing.expect_value(t, e3, Error.Gap)
	// After the ack a clock rollback to an unseen older tick is refused.
	r4, e4 := occurrence_run(root, oc_req("2024-02-29T11:55:01Z", 2, true))
	defer occurrence_result_destroy(&r4)
	testing.expect_value(t, e4, Error.Rollback)
	// An exact retry after the ack still returns the settled row.
	r5, e5 := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true))
	defer occurrence_result_destroy(&r5)
	testing.expect_value(t, e5, Error.None)
	testing.expect_value(t, r5.verdict, Occurrence_Verdict.Duplicate)
	testing.expect_value(t, r5.snapshot.phase, Phase.Confirmed)
	testing.expect_value(t, r5.snapshot.committed, i64(1))
	testing.expect_value(t, r5.snapshot.token, first.snapshot.token)
	// The next second is accepted at the next position.
	r6, e6 := occurrence_run(root, oc_req("2024-02-29T12:05:01Z", 2, true))
	defer occurrence_result_destroy(&r6)
	testing.expect_value(t, e6, Error.None)
	testing.expect(t, r6.accepted)
	testing.expect(t, r6.snapshot.token != first.snapshot.token)
}

@(test)
bound_sources_and_ordinary_sources_never_mix :: proc(t: ^testing.T) {
	root := oc_fresh(t)
	res, err := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true))
	defer occurrence_result_destroy(&res)
	testing.expect_value(t, err, Error.None)
	// Ordinary receive cannot insert into the bound source.
	oc_files += 1
	name := fmt.tprintf("oc%d.env", oc_files)
	testing.expect(t, oc_inbox(root, name, oc_envelope("routine.report", "plain", 2, "x")))
	_, rerr := receive(root, Receive_Request{ident = Ident{instance = "local", source = "routine.report", event = "plain"}, position = 2, file = name})
	testing.expect_value(t, rerr, Error.Conflict)
	// An ordinary source of the same name blocks the occurrence in the other order.
	oc_files += 1
	name2 := fmt.tprintf("oc%d.env", oc_files)
	testing.expect(t, oc_inbox(root, name2, oc_envelope("routine.fresh", "plain", 1, "x")))
	snap, serr := receive(root, Receive_Request{ident = Ident{instance = "local", source = "routine.fresh", event = "plain"}, position = 1, file = name2})
	defer snapshot_destroy(&snap)
	testing.expect_value(t, serr, Error.None)
	blocked, berr := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true, "fresh"))
	defer occurrence_result_destroy(&blocked)
	testing.expect_value(t, berr, Error.Conflict)
	// Other ordinary sources keep working after a binding exists.
	oc_files += 1
	name3 := fmt.tprintf("oc%d.env", oc_files)
	testing.expect(t, oc_inbox(root, name3, oc_envelope("feed", "e1", 1, "x")))
	feed, ferr := receive(root, Receive_Request{ident = Ident{instance = "local", source = "feed", event = "e1"}, position = 1, file = name3})
	defer snapshot_destroy(&feed)
	testing.expect_value(t, ferr, Error.None)
	// The reopened store keeps validating with the additive table present.
	again, aerr := replay(root, Ident{instance = "local", source = "routine.report", event = "at.20240229T120000Z"})
	defer snapshot_destroy(&again)
	testing.expect_value(t, aerr, Error.None)
}

@(test)
second_routine_wrong_instance_and_second_instance_are_independent :: proc(t: ^testing.T) {
	root := oc_fresh(t)
	a, ea := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true))
	defer occurrence_result_destroy(&a)
	b, eb := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true, "second"))
	defer occurrence_result_destroy(&b)
	testing.expect_value(t, ea, Error.None)
	testing.expect_value(t, eb, Error.None)
	testing.expect_value(t, occurrence_source(&b), "routine.second")
	testing.expect(t, a.snapshot.token != b.snapshot.token)
	wrong := oc_req("2024-02-29T12:00:01Z", 1, true)
	wrong.instance = "other"
	w, ew := occurrence_run(root, wrong)
	defer occurrence_result_destroy(&w)
	testing.expect_value(t, ew, Error.Wrong_Instance)
	// A separate instance with identical IDs is a separate store.
	root2 := oc_fresh(t, "other")
	other := oc_req("2024-02-29T12:00:01Z", 1, true)
	other.instance = "other"
	c, ec := occurrence_run(root2, other)
	defer occurrence_result_destroy(&c)
	testing.expect_value(t, ec, Error.None)
	testing.expect_value(t, occurrence_event(&c), occurrence_event(&a))
	testing.expect(t, c.snapshot.token != a.snapshot.token)
}

@(test)
cancellation_before_the_commit_writes_nothing :: proc(t: ^testing.T) {
	root := oc_fresh(t)
	request_cancel()
	res, err := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true))
	clear_cancel()
	defer occurrence_result_destroy(&res)
	testing.expect_value(t, err, Error.Cancelled)
	_, rerr := replay(root, Ident{instance = "local", source = "routine.report", event = "at.20240229T120000Z"})
	testing.expect_value(t, rerr, Error.Unknown_Event)
	retry, e2 := occurrence_run(root, oc_req("2024-02-29T12:00:01Z", 1, true))
	defer occurrence_result_destroy(&retry)
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, retry.accepted)
}

@(test)
invalid_input_is_refused_before_the_store_is_opened :: proc(t: ^testing.T) {
	missing := fmt.tprintf("%s/no-such-store", TEST_ROOT)
	cases := [?]Occurrence_Request {
		{instance = "local", routine = "report", observed = "2024-02-29T12:00:01Z", zone = "UTC", every = "7m", position = 1},
		{instance = "local", routine = "report", observed = "2024-02-29T12:00:01Z", zone = "UTC", position = 1},
		{instance = "local", routine = "report", observed = "2024-02-29T12:00:01Z", zone = "UTC", every = "5m", cron = "* * * * * *", position = 1},
		{instance = "local", routine = "report", observed = "2024-02-30T12:00:01Z", zone = "UTC", every = "5m", position = 1},
		{instance = "local", routine = "report", observed = "2024-02-29T12:00:01+00:00", zone = "UTC", every = "5m", position = 1},
		{instance = "local", routine = "report", observed = "2024-02-29T12:00:01Z", zone = "UTC", every = "5m", position = 0},
		{instance = "local", routine = "bad routine", observed = "2024-02-29T12:00:01Z", zone = "UTC", every = "5m", position = 1},
		{instance = "local", routine = "report", observed = "2024-02-29T12:00:01Z", zone = "UTC", every = "5m", position = 1, binding = {policy = "nope"}},
		{instance = "local", routine = "report", observed = "2024-02-29T12:00:01Z", zone = "UTC", every = "5m", position = 1, workflow = {has_queued = true}},
	}
	for c, i in cases {
		res, err := occurrence_run(missing, c)
		occurrence_result_destroy(&res)
		testing.expectf(t, err == .Invalid_Input, "case %d gave %v", i, err)
	}
	// A valid request against a missing store reports the store.
	ok := oc_req("2024-02-29T12:00:01Z", 1)
	res, err := occurrence_run(missing, ok)
	occurrence_result_destroy(&res)
	testing.expect_value(t, err, Error.Missing_Store)
}

@(test)
zones_are_explicit_and_unsafe_names_are_refused :: proc(t: ^testing.T) {
	root := oc_fresh(t)
	for bad in ([?]string{"", "Mars/Base", "america/new_york", "../etc/passwd", "/etc/localtime", "America/../UTC", "America//New_York", "Local", "localtime", "America/New_York ", "UTC0", "utc", "a\x00b", ":America/New_York"}) {
		req := oc_req("2024-02-29T12:00:01Z", 1)
		req.zone = bad
		res, err := occurrence_run(root, req)
		occurrence_result_destroy(&res)
		testing.expectf(t, err == .Invalid_Input, "zone %q gave %v", bad, err)
	}
	// Repeated folds, gaps and the ambient TZ variable.
	prior := posix.getenv("TZ")
	_ = posix.setenv("TZ", "Asia/Tokyo", true)
	defer if prior == nil {
		_ = posix.unsetenv("TZ")
	} else {
		_ = posix.setenv("TZ", prior, true)
	}
	fold := Occurrence_Request {
		instance = "local", routine = "report", observed = "2024-11-03T07:00:00Z", zone = "America/New_York",
		cron = "0 30 1 3 11 *", position = 1,
	}
	res, err := occurrence_run(root, fold)
	defer occurrence_result_destroy(&res)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, res.verdict, Occurrence_Verdict.New)
	buf: [20]u8
	testing.expect_value(t, occurrence.format_second(res.evaluation.selected, buf[:]), "2024-11-03T06:30:00Z")
	earlier := fold
	earlier.observed = "2024-11-03T06:30:00Z"
	r2, e2 := occurrence_run(root, earlier)
	defer occurrence_result_destroy(&r2)
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, occurrence.format_second(r2.evaluation.selected, buf[:]), "2024-11-03T05:30:00Z")
	// The wall second inside the spring gap does not exist.
	gap := Occurrence_Request {
		instance = "local", routine = "report", observed = "2024-03-10T12:00:00Z", zone = "America/New_York",
		cron = "0 30 2 10 3 *", position = 1,
	}
	r3, e3 := occurrence_run(root, gap)
	defer occurrence_result_destroy(&r3)
	testing.expect_value(t, e3, Error.None)
	testing.expect_value(t, occurrence.format_second(r3.evaluation.selected, buf[:]), "2023-03-10T07:30:00Z")
	// A zone with a half hour offset converts the wall clock exactly.
	india := Occurrence_Request {
		instance = "local", routine = "report", observed = "2024-01-01T10:00:00Z", zone = "Asia/Kolkata",
		cron = "0 45 * * * *", position = 1,
	}
	r4, e4 := occurrence_run(root, india)
	defer occurrence_result_destroy(&r4)
	testing.expect_value(t, e4, Error.None)
	testing.expect_value(t, occurrence.format_second(r4.evaluation.selected, buf[:]), "2024-01-01T09:15:00Z")
}

// Failed COMMITs need the fault build; set_fault is in store_darwin_test.odin.
when EVENTSTORE_FAULTS {
	@(test)
	an_occurrence_commit_that_cannot_be_ended_is_never_accepted :: proc(t: ^testing.T) {
		defer clear_fault()
		root := oc_fresh(t)
		req := oc_req("2024-02-29T12:00:01Z", 1, true)
		event := Ident{instance = "local", source = "routine.report", event = "at.20240229T120000Z"}
		set_fault("stuck@commit-occurrence")
		res, err := occurrence_run(root, req)
		clear_fault()
		testing.expect_value(t, err, Error.Uncertain)
		testing.expect(t, !res.accepted && !res.snapshot.found)
		occurrence_result_destroy(&res)
		gone, rerr := replay(root, event)
		snapshot_destroy(&gone)
		testing.expect_value(t, rerr, Error.Unknown_Event)

		set_fault("lost@commit-occurrence")
		once, lerr := occurrence_run(root, req)
		clear_fault()
		defer occurrence_result_destroy(&once)
		testing.expect_value(t, lerr, Error.None)
		testing.expect(t, once.accepted)
		again, aerr := occurrence_run(root, req)
		defer occurrence_result_destroy(&again)
		testing.expect_value(t, aerr, Error.None)
		testing.expect_value(t, again.verdict, Occurrence_Verdict.Duplicate)
		testing.expect_value(t, again.snapshot.token, once.snapshot.token)
	}
}
