#+test
package appmodel

import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"

import appservice "../appservice"

@(private = "file")
LIMIT :: 10 * time.Second

@(private = "file")
Script :: enum u8 {
	Publish_Then_Fail_Then_Block,
	Block_First,
	Plain,
	Sequence, // Sequence_Statuses, one per read
}

// Published first, then a failure, rows, a failure, nothing new and More. Then
// nothing new twice and a failure, for the reads that follow actions.
@(private = "file", rodata)
sequence_statuses := [?]Read_Status{.Published, .Failed, .Published, .Failed, .Unchanged, .More, .Unchanged, .Unchanged, .Failed}

@(private = "file")
Fake :: struct {
	script:  Script,
	opened:  int, // worker only until the join
	closed:  int,
	reads:   int,
	refuse:  bool, // open fails
	started: sync.Sema, // one post per read or act
	gate:    sync.Sema,
	order:   [8]u8,
	order_n: int,
}

@(private = "file")
fake: ^Fake // set per test before the worker starts; tests run one at a time

@(private = "file")
note :: proc(f: ^Fake, c: u8) {
	if f.order_n < len(f.order) {
		f.order[f.order_n] = c
		f.order_n += 1
	}
}

@(private = "file")
fake_open :: proc(env: Env, a: mem.Allocator) -> (rawptr, bool) {
	f := fake
	if f.refuse {return nil, false}
	f.opened += 1
	return f, true
}

@(private = "file")
fake_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^Draft, problem: ^Problem) -> Read_Status {
	f := (^Fake)(state)
	f.reads += 1
	n := f.reads
	note(f, 'r')
	sync.sema_post(&f.started)
	switch f.script {
	case .Publish_Then_Fail_Then_Block:
		if n == 2 {
			problem_set(problem, "boom")
			return .Failed
		}
		if n >= 3 {
			sync.sema_wait_with_timeout(&f.gate, LIMIT)
			return .Unchanged
		}
	case .Block_First:
		if n == 1 {sync.sema_wait_with_timeout(&f.gate, LIMIT)}
	case .Plain:
	case .Sequence:
		status := sequence_statuses[min(n, len(sequence_statuses)) - 1]
		if status == .Failed {problem_set(problem, "boom")}
		if status == .Published || status == .More {
			value, ok := draft_new(draft, int)
			if !ok {return .Unchanged}
			value^ = n
		}
		return status
	}
	value, ok := draft_new(draft, int)
	if !ok {return .Unchanged}
	value^ = n
	return .Published
}

@(private = "file")
fake_act :: proc(state: rawptr, action: Action, stop: ^appservice.Signal) -> u8 {
	f := (^Fake)(state)
	note(f, 'a')
	sync.sema_post(&f.started)
	return 7
}

@(private = "file")
fake_close :: proc(state: rawptr) {
	(^Fake)(state).closed += 1
}

@(private = "file")
source :: proc(id: string) -> Source {
	return {id = id, open = fake_open, read = fake_read, act = fake_act, close = fake_close, visible_ms = 100, hidden_ms = MAX_PERIOD_MS}
}

@(private = "file")
wait_started :: proc(t: ^testing.T, f: ^Fake) {
	testing.expect(t, sync.sema_wait_with_timeout(&f.started, LIMIT), "the worker did no job")
}

@(private = "file")
publish_int :: proc(t: ^testing.T, h: ^Hub, section, value: int) {
	snapshot, draft, ok := snapshot_begin(h)
	testing.expect(t, ok)
	p, made := draft_new(&draft, int)
	testing.expect(t, made)
	p^ = value
	hub_publish(h, section, snapshot, draft)
}

@(test)
take_moves_once :: proc(t: ^testing.T) {
	h, ok := hub_create({}, []Source{source("a")}, context.allocator)
	testing.expect(t, ok)
	defer hub_destroy(h)
	m := Model{hub = h}
	defer model_destroy(&m)
	testing.expect_value(t, model_take(&m), Sections{})
	publish_int(t, h, 0, 41)
	testing.expect_value(t, model_take(&m), Sections{0})
	testing.expect(t, h.pending[0] == nil)
	value, has := model_data(&m, "a", int)
	testing.expect(t, has && value^ == 41)
	testing.expect_value(t, model_take(&m), Sections{})
	value, has = model_data(&m, "a", int)
	testing.expect(t, has && value^ == 41)
}

@(test)
newer_replaces_pending :: proc(t: ^testing.T) {
	h, ok := hub_create({}, []Source{source("a")}, context.allocator)
	testing.expect(t, ok)
	defer hub_destroy(h)
	m := Model{hub = h}
	defer model_destroy(&m)
	publish_int(t, h, 0, 1)
	first_revision := h.pending[0].revision
	publish_int(t, h, 0, 2)
	testing.expect(t, h.pending[0].revision > first_revision)
	testing.expect_value(t, model_take(&m), Sections{0})
	value, has := model_data(&m, "a", int)
	testing.expect(t, has && value^ == 2)
}

@(test)
typed_access :: proc(t: ^testing.T) {
	h, ok := hub_create({}, []Source{source("a")}, context.allocator)
	testing.expect(t, ok)
	defer hub_destroy(h)
	m := Model{hub = h}
	defer model_destroy(&m)
	_, has := model_data(&m, "a", int)
	testing.expect(t, !has)
	publish_int(t, h, 0, 3)
	model_take(&m)
	_, wrong := model_data(&m, "a", u32)
	testing.expect(t, !wrong)
	_, unknown := model_data(&m, "b", int)
	testing.expect(t, !unknown)
	value, right := model_data(&m, "a", int)
	testing.expect(t, right && value^ == 3)
}

@(test)
failed_keeps_data :: proc(t: ^testing.T) {
	f := Fake{script = .Publish_Then_Fail_Then_Block}
	fake = &f
	defer fake = nil
	h, ok := hub_create({}, []Source{source("a")}, context.allocator)
	testing.expect(t, ok)
	s, sok := appservice.open(-1, {1, 4}, context.allocator)
	testing.expect(t, sok)
	testing.expect_value(t, appservice.spawn(s, hub_service(h)), appservice.Spawn_Error.None)
	wait_started(t, &f) // read 1 runs
	hub_refresh(h)
	wait_started(t, &f) // read 2 runs, read 1 is published
	hub_refresh(h)
	wait_started(t, &f) // read 3 blocks, read 2 has set the problem
	m := Model{hub = h}
	testing.expect_value(t, model_take(&m), Sections{0})
	value, has := model_data(&m, "a", int)
	testing.expect(t, has && value^ == 1)
	testing.expect(t, m.health[0].failed)
	testing.expect_value(t, problem_text(&m.health[0].problem), "boom")
	sync.sema_post(&f.gate)
	testing.expect(t, appservice.shutdown(s, 10_000))
	// Read 3 worked again, so the problem goes away and the data stays.
	testing.expect_value(t, model_take(&m), Sections{0})
	testing.expect(t, !m.health[0].failed)
	value, has = model_data(&m, "a", int)
	testing.expect(t, has && value^ == 1)
	model_destroy(&m)
	hub_destroy(h)
}

// The worker's own read, without its thread: every change of health reaches the
// model, rows stay across failures and More asks for the next read.
@(test)
health_transitions :: proc(t: ^testing.T) {
	f := Fake{script = .Sequence}
	fake = &f
	defer fake = nil
	h, ok := hub_create({}, []Source{source("a"), source("b")}, context.allocator)
	if !testing.expect(t, ok) {return}
	defer hub_destroy(h)
	m := Model{hub = h}
	defer model_destroy(&m)
	w: Worker
	signal: appservice.Signal
	Step :: struct {
		failed: bool,
		value:  int,
		full:   bool, // asked for before the read
	}
	steps := [?]Step{{false, 1, false}, {true, 1, true}, {false, 3, false}, {true, 3, false}, {false, 3, false}, {false, 6, false}}
	for step, i in steps {
		if step.full {w.full += {0}}
		read_section(&w, h, 0, &signal)
		testing.expectf(t, model_take(&m) == Sections{0}, "read %d changed nothing", i + 1)
		testing.expect_value(t, m.health[0].failed, step.failed)
		testing.expect_value(t, problem_text(&m.health[0].problem), "boom" if step.failed else "")
		value, has := model_data(&m, "a", int)
		testing.expect(t, has && value^ == step.value)
		// A failed full read is still owed.
		testing.expect_value(t, 0 in w.full, step.full)
		testing.expect_value(t, 0 in w.soon, i == len(steps) - 1)
		testing.expect_value(t, m.health[0].acted, u64(0))
		w.full = {}
	}

	// Runs one action to its result and returns its ticket.
	run :: proc(t: ^testing.T, h: ^Hub, m: ^Model, section: int) -> u64 {
		ticket, posted := hub_post(h, section, 1, 0)
		testing.expect(t, posted)
		action, begun := hub_begin_action(h)
		testing.expect(t, begun)
		hub_finish_action(h, action, 0)
		_, delivered := model_outcome(m)
		testing.expect(t, delivered)
		return ticket
	}

	// A finished action alone changes nothing the model holds. The next read says
	// that it came after it, though it found nothing new; the one after is quiet.
	first := run(t, h, &m, 0)
	testing.expect_value(t, model_take(&m), Sections{})
	testing.expect_value(t, m.health[0].acted, u64(0))
	// Another section's action is none of this one's.
	run(t, h, &m, 1)
	read_section(&w, h, 0, &signal) // unchanged
	testing.expect_value(t, model_take(&m), Sections{0})
	testing.expect_value(t, m.health[0].acted, first)
	read_section(&w, h, 0, &signal) // unchanged
	testing.expect_value(t, model_take(&m), Sections{})

	// A failed read covers what finished before it, and a later ticket covers the
	// earlier ones.
	run(t, h, &m, 0)
	later := run(t, h, &m, 0)
	read_section(&w, h, 0, &signal) // failed
	testing.expect_value(t, model_take(&m), Sections{0})
	testing.expect(t, m.health[0].failed)
	testing.expect_value(t, m.health[0].acted, later)

	// So does a read that had no memory for its snapshot.
	last := run(t, h, &m, 0)
	none := Failing{backing = context.allocator}
	backing := h.allocator
	h.allocator = {procedure = failing_proc, data = &none} // no worker runs
	read_section(&w, h, 0, &signal)
	h.allocator = backing
	testing.expect(t, none.failed)
	testing.expect_value(t, model_take(&m), Sections{0})
	testing.expect_value(t, problem_text(&m.health[0].problem), "Not enough memory.")
	testing.expect_value(t, m.health[0].acted, last)
}

// A diagnosis of damaged data ends the refresh that found it and keeps the
// failed health; a failure that could pass keeps the refresh owed.
@(test)
damage_ends_a_refresh :: proc(t: ^testing.T) {
	Damage :: struct {
		status:    Read_Status,
		asked:     int,
		refreshes: int, // reads that were told to read in full
	}
	read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^Draft, problem: ^Problem) -> Read_Status {
		d := (^Damage)(state)
		d.asked += 1
		if full {d.refreshes += 1}
		problem_set(problem, "damaged")
		return d.status
	}
	// Set before the hub opens the source, and used by this test alone.
	@(static) damage: Damage
	damage = {status = .Damaged}
	open :: proc(env: Env, a: mem.Allocator) -> (rawptr, bool) {return &damage, true}
	close :: proc(state: rawptr) {}
	h, ok := hub_create({}, []Source{{id = "a", open = open, read = read, close = close, visible_ms = 100, hidden_ms = 100}}, context.allocator)
	if !testing.expect(t, ok) {return}
	defer hub_destroy(h)
	m := Model{hub = h}
	defer model_destroy(&m)
	w: Worker
	signal: appservice.Signal
	for refresh in 1 ..= 2 {
		w.full += {0}
		read_section(&w, h, 0, &signal)
		testing.expect(t, !(0 in w.full), "the refresh stayed owed")
		for _ in 0 ..< 3 {read_section(&w, h, 0, &signal)}
		testing.expect_value(t, damage.refreshes, refresh)
		testing.expect_value(t, damage.asked, 4 * refresh)
		model_take(&m)
		testing.expect(t, m.health[0].failed)
		testing.expect_value(t, problem_text(&m.health[0].problem), "damaged")
	}
	damage.status = .Failed
	w.full += {0}
	read_section(&w, h, 0, &signal)
	testing.expect(t, 0 in w.full)
}

@(test)
room :: proc(t: ^testing.T) {
	h, ok := hub_create({}, []Source{source("a")}, context.allocator)
	testing.expect(t, ok)
	defer hub_destroy(h)
	m := Model{hub = h}
	defer model_destroy(&m)
	for i in 1 ..= 16 {
		ticket, accepted := hub_post(h, 0, 1, u64(i))
		testing.expect(t, accepted && ticket == u64(i))
	}
	_, accepted := hub_post(h, 0, 1, 17)
	testing.expect(t, !accepted, "a seventeenth action was accepted")
	for {
		action, more := hub_begin_action(h)
		if !more {break}
		hub_finish_action(h, action, 0)
	}
	_, accepted = hub_post(h, 0, 1, 17)
	testing.expect(t, !accepted, "accepted while sixteen outcomes wait")
	outcome, got := model_outcome(&m)
	testing.expect(t, got && outcome.ticket == 1 && outcome.key == 1)
	_, accepted = hub_post(h, 0, 1, 17)
	testing.expect(t, accepted)
	_, accepted = hub_post(h, 5, 1, 1)
	testing.expect(t, !accepted, "an unknown section was accepted")
}

@(test)
actions_first :: proc(t: ^testing.T) {
	f := Fake{script = .Block_First}
	fake = &f
	defer fake = nil
	h, ok := hub_create({}, []Source{source("a")}, context.allocator)
	testing.expect(t, ok)
	s, sok := appservice.open(-1, {1, 4}, context.allocator)
	testing.expect(t, sok)
	testing.expect_value(t, appservice.spawn(s, hub_service(h)), appservice.Spawn_Error.None)
	wait_started(t, &f) // read 1 blocks
	hub_refresh(h)
	_, accepted := hub_post(h, 0, 1, 5)
	testing.expect(t, accepted)
	sync.sema_post(&f.gate)
	wait_started(t, &f) // the action
	wait_started(t, &f) // the next read
	testing.expect_value(t, string(f.order[:f.order_n]), "rar")
	testing.expect(t, appservice.shutdown(s, 10_000))
	m := Model{hub = h}
	outcome, got := model_outcome(&m)
	testing.expect(t, got && outcome.code == 7 && outcome.key == 5 && outcome.ticket == 1)
	model_destroy(&m)
	hub_destroy(h)
}

@(test)
stop_closes_sources :: proc(t: ^testing.T) {
	f := Fake{script = .Plain}
	fake = &f
	defer fake = nil
	h, ok := hub_create({}, []Source{source("a"), source("b")}, context.allocator)
	testing.expect(t, ok)
	s, sok := appservice.open(-1, {1, 4}, context.allocator)
	testing.expect(t, sok)
	testing.expect_value(t, appservice.spawn(s, hub_service(h)), appservice.Spawn_Error.None)
	wait_started(t, &f)
	wait_started(t, &f)
	testing.expect(t, appservice.shutdown(s, 10_000))
	testing.expect_value(t, f.opened, 2)
	testing.expect_value(t, f.closed, 2)
	hub_destroy(h)

	// An action still queued at the stop is settled once and never run.
	queued := Fake{script = .Block_First}
	fake = &queued
	h, ok = hub_create({}, []Source{source("a")}, context.allocator)
	testing.expect(t, ok)
	s, sok = appservice.open(-1, {1, 4}, context.allocator)
	testing.expect(t, sok)
	testing.expect_value(t, appservice.spawn(s, hub_service(h)), appservice.Spawn_Error.None)
	wait_started(t, &queued) // read 1 blocks
	_, accepted := hub_post(h, 0, 1, 5)
	testing.expect(t, accepted)
	testing.expect_value(t, hub_stop(h), 1)
	testing.expect_value(t, hub_stop(h), 1)
	_, accepted = hub_post(h, 0, 1, 6)
	testing.expect(t, !accepted, "accepted after the stop, with room to spare")
	_, begun := hub_begin_action(h)
	testing.expect(t, !begun)
	sync.sema_post(&queued.gate)
	testing.expect(t, appservice.shutdown(s, 10_000))
	testing.expect_value(t, hub_stop(h), 1)
	for c in queued.order[:queued.order_n] {
		testing.expect(t, c != 'a', "the stopped action ran")
	}
	testing.expect_value(t, queued.closed, queued.opened)
	m := Model{hub = h}
	outcome, got := model_outcome(&m)
	testing.expect(t, got && outcome.code == CODE_STOPPED && outcome.ticket == 1 && outcome.key == 5)
	_, got = model_outcome(&m)
	testing.expect(t, !got, "the action was settled twice")
	model_destroy(&m)
	hub_destroy(h)
}

@(test)
create_refuses :: proc(t: ^testing.T) {
	ids := [MAX_SECTIONS + 1]string {
		"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q",
	}
	many: [MAX_SECTIONS + 1]Source
	for id, i in ids {
		many[i] = source(id)
	}
	_, ok := hub_create({}, many[:], context.allocator)
	testing.expect(t, !ok, "seventeen sources")
	refuse :: proc(t: ^testing.T, sources: []Source, what: string) {
		h, ok := hub_create({}, sources, context.allocator)
		testing.expect(t, !ok, what)
		if ok {hub_destroy(h)}
	}
	refuse(t, []Source{source("")}, "empty id")
	refuse(t, []Source{source("a"), source("a")}, "repeated id")
	bad := source("a")
	bad.open = nil
	refuse(t, []Source{bad}, "no open")
	bad = source("a")
	bad.read = nil
	refuse(t, []Source{bad}, "no read")
	bad = source("a")
	bad.close = nil
	refuse(t, []Source{bad}, "no close")
	for period in ([]int{99, 3_600_001}) {
		bad = source("a")
		bad.visible_ms = period
		refuse(t, []Source{bad}, "visible period")
		bad = source("a")
		bad.hidden_ms = period
		refuse(t, []Source{bad}, "hidden period")
	}
	h, fine := hub_create({}, many[:MAX_SECTIONS], context.allocator)
	testing.expect(t, fine)
	hub_destroy(h)
}

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int, // allocations that still succeed
	failed:  bool,
}

@(private = "file")
failing_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {
			f.failed = true
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
allocation_failures :: proc(t: ^testing.T) {
	// The test allocator reports leaks and double frees.
	for limit in 0 ..< 32 {
		failing := Failing{backing = context.allocator, left = limit}
		a := mem.Allocator{procedure = failing_proc, data = &failing}
		h, ok := hub_create({}, []Source{source("a"), source("b")}, a)
		if ok {
			m := Model{hub = h}
			for section in 0 ..< 2 {
				snapshot, draft, begun := snapshot_begin(h)
				if !begun {continue}
				if value, made := draft_new(&draft, int); made {value^ = section}
				hub_publish(h, section, snapshot, draft)
			}
			model_take(&m)
			model_destroy(&m)
			hub_destroy(h)
		}
		if !failing.failed {
			testing.expect(t, ok)
			testing.expect(t, limit >= 4, "create and publish allocate at least four times")
			return
		}
	}
	testing.fail_now(t, "the allocations never all succeeded")
}
