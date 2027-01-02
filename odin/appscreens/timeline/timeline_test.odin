#+test
#+build darwin
package timeline_screen

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import appmodel "../../appmodel"
import flowplan "../../flowplan"
import fr "../../flowrun"
import runhost "../../runhost"
import rs "../../runstate"
import runstore "../../runstore"
import timelinefixture "../../../tests/app_runs/timelinefixture"

// ---- a store in memory -------------------------------------------------------

Fake_Run :: struct {
	header:  rs.Header,
	records: [dynamic]rs.Record,
	reason:  runstore.Reason,
	partial: int, // records reported before a failure
	stamp:   u64, // changes when the journal does
	missing: bool,
}

Fake :: struct {
	runs:       map[u64]^Fake_Run,
	files:      map[string][]u8, // keys and values are cloned
	file_state: File_State, // .Read: the files map answers
	clock:      u64,
	stamps:     int,
	journals:   int,
	reads:      int,
}

fake_done :: proc(f: ^Fake) {
	for _, run in f.runs {
		run_free(run)
	}
	delete(f.runs)
	for name, bytes in f.files {
		delete(name)
		delete(bytes)
	}
	delete(f.files)
}

// False leaves the files as they were.
fake_put :: proc(f: ^Fake, name: string, bytes: []u8) -> bool {
	copied, err := make([]u8, len(bytes))
	if err != nil {return false}
	copy(copied, bytes)
	if old, found := &f.files[name]; found {
		delete(old^)
		old^ = copied
		return true
	}
	key, kerr := strings.clone(name)
	if kerr != nil {
		delete(copied)
		return false
	}
	f.files[key] = copied
	// An insertion that could not grow the map drops the entry without a word.
	if !(key in f.files) {
		delete(key)
		delete(copied)
		return false
	}
	return true
}

@(private = "file")
fake_stamp :: proc(user: rawptr, home: string, run: u64) -> (Stamp, File_State) {
	f := (^Fake)(user)
	f.stamps += 1
	r, ok := f.runs[run]
	if !ok || r.missing {return {}, .Missing}
	return {inode = run, size = r.stamp}, .Read
}

@(private = "file")
fake_journal :: proc(user: rawptr, home: string, run: u64, observe: runstore.Observer, ctx: rawptr) -> (rs.Header, runstore.Reason) {
	f := (^Fake)(user)
	f.journals += 1
	r, ok := f.runs[run]
	if !ok {return {}, .Missing}
	count := len(r.records) if r.reason == .None else min(r.partial, len(r.records))
	observe(ctx, 1, {}, nil)
	for i in 0 ..< count {
		record := r.records[i]
		observe(ctx, record.revision, {}, &record)
	}
	if r.reason != .None {return {}, r.reason}
	return r.header, .None
}

@(private = "file")
fake_file :: proc(user: rawptr, home: string, run: u64, name: string, buf: []u8) -> (int, File_State) {
	f := (^Fake)(user)
	f.reads += 1
	if f.file_state != .Read {return 0, f.file_state}
	bytes, ok := f.files[name]
	if !ok {return 0, .Missing}
	if len(bytes) > len(buf) {return 0, .Refused}
	return copy(buf, bytes), .Read
}

@(private = "file")
fake_now :: proc(user: rawptr) -> u64 {
	return (^Fake)(user).clock
}

fake_store :: proc(f: ^Fake) -> Store {
	return {user = f, stamp = fake_stamp, journal = fake_journal, file = fake_file, now_ms = fake_now}
}

digest_of :: proc(bytes: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, bytes)
	sha2.final(&ctx, out[:])
	return
}

fake_key :: proc(run: u64, serial: u32, attempt: u64, definition: [32]u8 = {}) -> rs.Key {
	return {
		identity = {run_id = run, definition = definition},
		ticket   = fr.Ticket{run_id = run, serial = serial, step = serial - 1},
		attempt  = attempt,
	}
}

@(private = "file")
run_free :: proc(r: ^Fake_Run) {
	delete(r.records)
	free(r)
}

// Two steps, attempts 1 and 2: step a from 0 to 10 ms, step q from 20 (issued
// at 10) to 3020 ms with output. ended false: q is still running. nil when it
// cannot be built, and then the runs are as they were.
fake_history :: proc(f: ^Fake, run: u64, output: string, ended := true, definition: [32]u8 = {}, wave: u32 = 0) -> ^Fake_Run {
	r, err := new(Fake_Run)
	if err != nil {return nil}
	// Room for every record: no append below can fail or move one.
	if reserve(&r.records, 6) != nil {
		run_free(r)
		return nil
	}
	r.header = {identity = {run_id = run, definition = definition}, start_ms = 1000}
	a, q := fake_key(run, 1, 1, definition), fake_key(run, 2, 2, definition)
	q.ticket.wave = wave // not zero: q is a worker of a fan-out
	add :: proc(r: ^Fake_Run, now: u64, op: rs.Operation, key: rs.Key) -> ^rs.Record {
		revision := u64(len(r.records) + 2)
		append(&r.records, rs.Record{revision = revision, now_ms = now, event = {op = op, key = key}})
		return &r.records[len(r.records) - 1]
	}
	issue :: proc(record: ^rs.Record, key: rs.Key) {
		record.issued[0], record.issued_count = key, 1
		record.event.key = {}
	}
	close :: proc(record: ^rs.Record, key: rs.Key, output: rs.Ref) {
		record.event.outcome = .Success
		record.closed[0] = {ticket = key.ticket, attempt = key.attempt, disposition = .Success, output = output}
		record.closed_count = 1
	}
	issue(add(r, 1000, .Reserve, a), a)
	add(r, 1000, .Dispatch, a)
	close(add(r, 1010, .Complete, a), a, {})
	issue(add(r, 1010, .Reserve, q), q)
	add(r, 1020, .Dispatch, q)
	if ended {
		ref := rs.Ref{size = u32(len(output)), hash = digest_of(transmute([]u8)output)}
		last := add(r, 4020, .Complete, q)
		close(last, q, ref)
		last.terminal.cause = .Succeeded
		name := runhost.result_name(q, ref)
		if !fake_put(f, string(name[:]), transmute([]u8)output) {
			run_free(r)
			return nil
		}
	}
	previous, replaced := f.runs[run]
	f.runs[run] = r
	if stored, found := f.runs[run]; !found || stored != r {
		run_free(r)
		return nil
	}
	if replaced {run_free(previous)}
	return r
}

// ---- the reader --------------------------------------------------------------

Fake_Read :: struct {
	status:  appmodel.Read_Status,
	data:    ^Data, // nil unless published
	problem: appmodel.Problem,
}

fake_read :: proc(r: ^Reader, full := false) -> (out: Fake_Read) {
	draft := appmodel.Draft{allocator = context.temp_allocator}
	out.status = reader_read(r, full, nil, &draft, &out.problem)
	if out.status == .Published {out.data = (^Data)(draft.data)}
	return
}

fake_show :: proc(t: ^testing.T, r: ^Reader, run, attempt: u64) -> bool {
	key, ok := show_key(run, attempt)
	if !testing.expect(t, ok && r != nil) {return false}
	return testing.expect_value(t, reader_act(r, {verb = VERB_SHOW, key = key}), u8(0))
}

fake_opened :: proc(t: ^testing.T, f: ^Fake) -> ^Reader {
	r, ok := reader_open(fake_store(f), "/home", context.allocator)
	if !testing.expect(t, ok) {return nil}
	return r
}

@(private = "file")
problem_of :: proc(p: ^appmodel.Problem) -> string {
	return appmodel.problem_text(p)
}

@(test)
keys :: proc(t: ^testing.T) {
	key, ok := show_key(12, 8190)
	testing.expect(t, ok)
	run, attempt := show_parts(key)
	testing.expect_value(t, run, u64(12))
	testing.expect_value(t, attempt, u64(8190))
	_, ok = show_key(MAX_RUN + 1, 0)
	testing.expect(t, !ok)
	_, ok = show_key(1, 8192)
	testing.expect(t, !ok)
	key, ok = show_key(0, 5)
	testing.expect(t, ok && key == 0)
}

@(test)
reads_on_change :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	run := fake_history(&f, 1, "answer")
	if !testing.expect(t, run != nil) {return}
	r := fake_opened(t, &f)
	if r == nil {return}
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)
	for _ in 1 ..< 10 {
		testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Unchanged)
	}
	testing.expect_value(t, f.journals, 1)
	run.stamp += 1
	fake_read(r)
	testing.expect_value(t, f.journals, 2)
	fake_read(r, full = true)
	testing.expect_value(t, f.journals, 3)
	fake_show(t, r, 0, 0)
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Unchanged)

	other: Fake
	defer fake_done(&other)
	paused := fake_opened(t, &other)
	if paused == nil {return}
	defer reader_close(paused)
	first := fake_read(paused)
	testing.expect_value(t, first.status, appmodel.Read_Status.Published)
	testing.expect_value(t, first.data.run, u64(0))
	testing.expect_value(t, fake_read(paused).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, fake_read(paused, full = true).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, other.stamps + other.journals + other.reads, 0)
}

@(test)
races_are_quiet :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	run := fake_history(&f, 1, "answer")
	if !testing.expect(t, run != nil) {return}
	run.reason = .Ownership_Lost
	r := fake_opened(t, &f)
	if r == nil {return}
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	for _ in 0 ..< 4 {
		testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Unchanged)
	}
	got := fake_read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, problem_of(&got.problem), "Run 1 changes too fast to read.")
	run.reason = .None
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)

	// Only five in a row on one run are told.
	other := fake_history(&f, 2, "answer")
	if !testing.expect(t, other != nil) {return}
	// Each race is over a journal that changed again, which alone resets nothing.
	races :: proc(t: ^testing.T, r: ^Reader, run: ^Fake_Run, count: int, loc := #caller_location) {
		for i in 0 ..< count {
			run.reason = .Ownership_Lost if i % 3 == 0 else (.Stale if i % 3 == 1 else .Busy)
			run.stamp += 1
			testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Unchanged, loc = loc)
		}
	}
	fifth :: proc(t: ^testing.T, r: ^Reader, run: ^Fake_Run, text: string) {
		run.stamp += 1
		got := fake_read(r)
		testing.expect_value(t, got.status, appmodel.Read_Status.Failed)
		testing.expect_value(t, problem_of(&got.problem), text)
	}
	races(t, r, run, 4)
	fake_show(t, r, 2, 0)
	races(t, r, other, 4)
	fifth(t, r, other, "Run 2 changes too fast to read.")
	fifth(t, r, other, "Run 2 changes too fast to read.") // stays at five
	other.reason = .None
	other.stamp += 1
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)
	races(t, r, other, 1)

	fake_show(t, r, 1, 0)
	// A missing journal.
	races(t, r, run, 4)
	run.missing = true
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)
	run.missing = false
	races(t, r, run, 4)
	// A refusal.
	run.reason = .Policy
	run.stamp += 1
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Failed)
	races(t, r, run, 4)
	// A success.
	run.reason = .None
	run.stamp += 1
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)
	races(t, r, run, 4)
	// Another attempt of the same run does not.
	fake_show(t, r, 1, 2)
	fifth(t, r, run, "Run 1 changes too fast to read.")
	// A pause does.
	fake_show(t, r, 0, 0)
	fake_show(t, r, 1, 0)
	races(t, r, run, 4)
}

@(test)
failed_read_keeps_data :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	run := fake_history(&f, 1, "answer")
	if !testing.expect(t, run != nil) {return}
	r := fake_opened(t, &f)
	if r == nil {return}
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	first := fake_read(r)
	testing.expect_value(t, len(first.data.events), 6)
	run.stamp, run.reason, run.partial = 1, .Corrupt, 3
	got := fake_read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Damaged)
	testing.expect_value(t, problem_of(&got.problem), "The journal of run 1 is damaged.")
	testing.expect(t, got.data == nil)
	testing.expect_value(t, f.journals, 2)
	// The same damaged bytes are not read again.
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Damaged)
	testing.expect_value(t, f.journals, 2)
	run.stamp, run.reason = 2, .None
	good := fake_read(r)
	testing.expect_value(t, good.status, appmodel.Read_Status.Published)
	testing.expect_value(t, len(good.data.events), 6)
	testing.expect_value(t, len(good.data.attempts), 2)
}

@(test)
events_match_cli :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fake_history(&f, 1, "answer") != nil) {return}
	r := fake_opened(t, &f)
	if r == nil {return}
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	got := fake_read(r)
	kinds := [?]string{"reserve", "dispatch", "complete", "reserve", "dispatch", "complete"}
	at := [?]u64{0, 0, 10, 10, 20, 3020}
	testing.expect_value(t, len(got.data.events), len(kinds))
	for line, i in got.data.events {
		names := runhost.event_row_names(line.row)
		testing.expect_value(t, names.kind, kinds[i])
		testing.expect_value(t, line.at, at[i])
		testing.expect_value(t, names.outcome, "success" if names.kind == "complete" else "")
		testing.expect_value(t, names.cause, "succeeded" if i == len(kinds) - 1 else "")
		testing.expect_value(t, line.row.revision, u64(i + 2))
	}
}

@(test)
names :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-1","id":"r","entryStepId":"a","nodes":[{"id":"n","kind":"literal","text":{"param":"one"}},{"id":"m","kind":"literal","text":{"param":"two"}}],"steps":[{"id":"a","nodeId":"n"},{"id":"q","nodeId":"m"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"q"}}],"parameters":[{"name":"one","type":"text"},{"name":"two","type":"text"}]}`
	definition := digest_of(transmute([]u8)source)
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fake_history(&f, 1, "answer", definition = definition) != nil) {return}
	if !testing.expect(t, fake_put(&f, "source", transmute([]u8)source)) {return}
	r := fake_opened(t, &f)
	if r == nil {return}
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	got := fake_read(r)
	testing.expect_value(t, len(got.data.steps), 2)
	if len(got.data.steps) == 2 {
		testing.expect_value(t, got.data.steps[0], "a")
		testing.expect_value(t, got.data.steps[1], "q")
	}
	changed, _ := strings.replace(source, `"id":"r"`, `"id":"s"`, 1, context.temp_allocator)
	if !testing.expect(t, fake_put(&f, "source", transmute([]u8)changed)) {return}
	other := fake_opened(t, &f)
	if other == nil {return}
	defer reader_close(other)
	fake_show(t, other, 1, 0)
	unnamed := fake_read(other)
	testing.expect_value(t, unnamed.status, appmodel.Read_Status.Published)
	testing.expect_value(t, len(unnamed.data.steps), 0)
}

// The output of the attempt as a new reader shows it.
@(private = "file")
shown :: proc(t: ^testing.T, f: ^Fake, attempt: u64) -> (Output_State, []string) {
	r := fake_opened(t, f)
	if r == nil {return .Not_Stored, nil}
	defer reader_close(r)
	fake_show(t, r, 1, attempt)
	got := fake_read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, got.data.attempt, attempt)
	return got.data.output, got.data.lines
}

@(test)
output_checked :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	run := fake_history(&f, 1, "answer")
	if !testing.expect(t, run != nil) {return}
	state, lines := shown(t, &f, 2)
	testing.expect_value(t, state, Output_State.Shown)
	testing.expect_value(t, len(lines), 1)
	if len(lines) == 1 {testing.expect_value(t, lines[0], "answer")}

	name := runhost.result_name(fake_key(1, 2, 2), run.records[len(run.records) - 1].closed[0].output)
	wrong := [?]string{"answeR", "answer!"}
	for bytes in wrong {
		if !testing.expect(t, fake_put(&f, string(name[:]), transmute([]u8)bytes)) {return}
		state, lines = shown(t, &f, 2)
		testing.expectf(t, state == .Damaged, "%s: %v", bytes, state)
		testing.expect_value(t, len(lines), 0)
	}
	// The same attempt and phase can acquire a different final receipt.
	reader := fake_opened(t, &f)
	if reader == nil {return}
	defer reader_close(reader)
	fake_show(t, reader, 1, 2)
	if !testing.expect(t, fake_put(&f, string(name[:]), transmute([]u8)string("answer"))) {return}
	first := fake_read(reader)
	testing.expect_value(t, first.data.output, Output_State.Shown)
	ref_b := rs.Ref{size = 6, hash = digest_of(transmute([]u8)string("second"))}
	run.records[len(run.records)-1].closed[0].output = ref_b
	run.stamp += 1
	missing := fake_read(reader)
	testing.expect_value(t, missing.data.output, Output_State.Not_Stored)
	testing.expect_value(t, len(missing.data.lines), 0)
	name_b := runhost.result_name(fake_key(1, 2, 2), ref_b)
	if !testing.expect(t, fake_put(&f, string(name_b[:]), transmute([]u8)string("second"))) {return}
	loaded := fake_read(reader, full = true)
	testing.expect_value(t, loaded.data.output, Output_State.Shown)
	if len(loaded.data.lines) == 1 {testing.expect_value(t, loaded.data.lines[0], "second")}
	testing.expect_value(t, len(loaded.data.lines), 1)
	run.missing = true
	_ = fake_read(reader)
	run.missing = false
	reads_before_return := f.reads
	returned := fake_read(reader)
	testing.expect_value(t, f.reads, reads_before_return + 1)
	testing.expect_value(t, returned.status, appmodel.Read_Status.Published)
	if returned.data != nil {
		testing.expect_value(t, returned.data.output, Output_State.Shown)
		if len(returned.data.lines) == 1 {testing.expect_value(t, returned.data.lines[0], "second")}
		testing.expect_value(t, len(returned.data.lines), 1)
	}
	// A replacement that is already stored is shown by an ordinary read.
	ref_c := rs.Ref{size = 5, hash = digest_of(transmute([]u8)string("third"))}
	name_c := runhost.result_name(fake_key(1, 2, 2), ref_c)
	if !testing.expect(t, fake_put(&f, string(name_c[:]), transmute([]u8)string("third"))) {return}
	run.records[len(run.records)-1].closed[0].output = ref_c
	run.stamp += 1
	direct := fake_read(reader)
	testing.expect_value(t, direct.status, appmodel.Read_Status.Published)
	if direct.data != nil {
		testing.expect_value(t, len(direct.data.lines), 1)
		if len(direct.data.lines) == 1 {testing.expect_value(t, direct.data.lines[0], "third")}
	}
	// Literal steps store no output.
	state, _ = shown(t, &f, 1)
	testing.expect_value(t, state, Output_State.Not_Stored)

	// Matching size and digest, but not UTF-8.
	other: Fake
	defer fake_done(&other)
	bad := [?]u8{0xff, 0xfe}
	if !testing.expect(t, fake_history(&other, 1, string(bad[:])) != nil) {return}
	state, lines = shown(t, &other, 2)
	testing.expect_value(t, state, Output_State.Damaged)
	testing.expect_value(t, len(lines), 0)
}

// The output of step q by a reader that knows its kind as kind, or not at all.
// The lines together must be the text when it is shown.
@(private = "file")
expect_output :: proc(t: ^testing.T, text: string, kind: Maybe(flowplan.Node_Kind), wave: u32, want: Output_State, damage := false, empties := -1, loc := #caller_location) {
	f: Fake
	defer fake_done(&f)
	run := fake_history(&f, 1, text, wave = wave)
	if !testing.expect(t, run != nil) {return}
	if damage {
		key := fake_key(1, 2, 2)
		key.ticket.wave = wave
		name := runhost.result_name(key, run.records[len(run.records) - 1].closed[0].output)
		other, err := make([]u8, len(text), context.temp_allocator)
		if !testing.expect(t, err == nil && len(other) > 0, loc = loc) {return}
		copy(other, text)
		other[len(other) - 1] ~= 1
		if !testing.expect(t, fake_put(&f, string(name[:]), other)) {return}
	}
	r := fake_opened(t, &f)
	if r == nil {return}
	defer reader_close(r)
	fake_show(t, r, 1, 2)
	first := fake_read(r)
	if !testing.expect(t, first.data != nil, loc = loc) {return}
	// The names of a run are read once: set them as a source would have.
	kinds: [2]flowplan.Node_Kind
	kinds[0] = .Literal
	if k, known := kind.?; known {
		kinds[1] = k
		r.kinds = kinds[:]
	}
	got := fake_read(r, full = true)
	r.kinds = nil
	if !testing.expect(t, got.data != nil, loc = loc) {return}
	testing.expect_value(t, got.data.output, want, loc = loc)
	if want != .Shown {
		testing.expect_value(t, len(got.data.lines), 0, loc = loc)
		return
	}
	joined, err := strings.concatenate(got.data.lines, context.temp_allocator)
	testing.expect(t, err == nil, loc = loc)
	// Joining loses empty lines: empties of them, then the last one, are counted.
	if empties >= 0 {
		if !testing.expect_value(t, len(got.data.lines), empties + 1, loc = loc) {return}
		testing.expect_value(t, got.data.lines[0], "", loc = loc)
		testing.expect_value(t, got.data.lines[empties], text[len(text) - 1:], loc = loc)
	}
	plain, _ := strings.remove_all(text, "\n", context.temp_allocator)
	testing.expectf(t, joined == plain, "%d bytes of %d", len(joined), len(plain), loc = loc)
}

@(test)
output_limits :: proc(t: ^testing.T) {
	a :: proc(n: int) -> string {return strings.repeat("a", n, context.temp_allocator)}
	for n in ([?]int{4096, 4097, 65536}) {
		expect_output(t, a(n), .Data, 0, .Shown)
	}
	expect_output(t, a(65537), .Data, 0, .Damaged)
	expect_output(t, a(4096), .Data, 1, .Shown)
	expect_output(t, a(4097), .Data, 1, .Damaged)
	expect_output(t, a(4096), .Agent, 0, .Shown)
	expect_output(t, a(4097), .Agent, 0, .Damaged)
	// Without the names, the widest bound of the wave.
	expect_output(t, a(65536), nil, 0, .Shown)
	expect_output(t, a(65537), nil, 0, .Damaged)
	expect_output(t, a(4096), nil, 1, .Shown)
	expect_output(t, a(4097), nil, 1, .Damaged)
	// Text and breaks in turn.
	expect_output(t, strings.repeat("a\n", 32768, context.temp_allocator), .Data, 0, .Shown)
	// As many lines as the bound allows: 65535 breaks, then one letter.
	breaks := strings.concatenate({strings.repeat("\n", 65535, context.temp_allocator), "x"}, context.temp_allocator)
	expect_output(t, breaks, .Data, 0, .Shown, empties = 65535)
	expect_output(t, a(65536), .Data, 0, .Damaged, damage = true)
}

@(test)
live_clock :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fake_history(&f, 1, "answer", ended = false) != nil) {return}
	f.clock = 6000
	r := fake_opened(t, &f)
	if r == nil {return}
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	first := fake_read(r)
	testing.expect(t, first.data.open)
	testing.expect_value(t, first.data.now, u64(5000))
	f.clock = 6999
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Unchanged)
	f.clock = 7000
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)

	f.clock = 500 // below the start: the machine started again
	below := fake_opened(t, &f)
	if below == nil {return}
	defer reader_close(below)
	fake_show(t, below, 1, 0)
	testing.expect_value(t, fake_read(below).data.now, u64(20))

	other: Fake
	defer fake_done(&other)
	if !testing.expect(t, fake_history(&other, 1, "answer") != nil) {return}
	other.clock = 6000
	ended := fake_opened(t, &other)
	if ended == nil {return}
	defer reader_close(ended)
	fake_show(t, ended, 1, 0)
	testing.expect_value(t, fake_read(ended).data.now, u64(3020))
	other.clock += 10_000
	testing.expect_value(t, fake_read(ended).status, appmodel.Read_Status.Unchanged)
}

@(private = "file")
wrapped :: proc(t: ^testing.T, text: string) -> []string {
	lines, ok := wrap(text, context.temp_allocator)
	testing.expect(t, ok)
	return lines
}

@(test)
wrapping :: proc(t: ^testing.T) {
	a := context.temp_allocator
	testing.expect_value(t, len(wrapped(t, strings.repeat("a", 80, a))), 1)
	long := wrapped(t, strings.repeat("a", 81, a))
	testing.expect_value(t, len(long), 2)
	if len(long) == 2 {testing.expect_value(t, long[1], "a")}
	wide := wrapped(t, strings.repeat("漢", 41, a))
	testing.expect_value(t, len(wide), 2)
	if len(wide) == 2 {
		testing.expect_value(t, wide[0], strings.repeat("漢", 40, a))
		testing.expect_value(t, wide[1], "漢")
	}
	words := strings.concatenate({strings.repeat("a", 70, a), " ", strings.repeat("b", 20, a)}, a)
	cut := wrapped(t, words)
	testing.expect_value(t, len(cut), 2)
	if len(cut) == 2 {
		testing.expect_value(t, cut[0], strings.repeat("a", 70, a))
		testing.expect_value(t, cut[1], strings.repeat("b", 20, a))
	}
	marked := strings.concatenate({strings.repeat("a", 80, a), "\u0301"}, a)
	testing.expect_value(t, len(wrapped(t, marked)), 1)
	blank := wrapped(t, "a\r\n\nb\n")
	testing.expect_value(t, len(blank), 3)
	if len(blank) == 3 {
		testing.expect_value(t, blank[0], "a")
		testing.expect_value(t, blank[1], "")
		testing.expect_value(t, blank[2], "b")
	}
	testing.expect_value(t, len(wrapped(t, "")), 0)
}

// Fails every allocation after the first `left` ones.
@(private)
Short :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private)
short_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Short)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.left == 0 {return nil, .Out_Of_Memory}
		s.left -= 1
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The fake refused at each of its allocations in turn: a history, a replaced
// output, a replaced run and a reader.
@(test)
fake_construction_unwinds :: proc(t: ^testing.T) {
	complete := false
	for left := 0; left < 64 && !complete; left += 1 {
		short := Short{backing = context.allocator, left = left}
		context.allocator = {procedure = short_proc, data = &short}
		f: Fake
		defer fake_done(&f)
		run := fake_history(&f, 1, "answer")
		if run == nil {
			testing.expect_value(t, len(f.runs), 0)
			for name, bytes in f.files {testing.expect(t, name != "" && string(bytes) == "answer")}
			continue
		}
		testing.expect_value(t, len(run.records), 6)
		name := runhost.result_name(fake_key(1, 2, 2), run.records[len(run.records) - 1].closed[0].output)
		if !fake_put(&f, string(name[:]), transmute([]u8)string("other!")) {
			testing.expect_value(t, string(f.files[string(name[:])]), "answer")
			continue
		}
		testing.expect_value(t, string(f.files[string(name[:])]), "other!")
		testing.expect_value(t, len(f.files), 1)
		again := fake_history(&f, 1, "answer")
		if again == nil {
			testing.expect(t, f.runs[1] == run)
			continue
		}
		testing.expect(t, f.runs[1] == again)
		reader, ok := reader_open(fake_store(&f), "/home", context.allocator)
		if !ok {
			testing.expect(t, reader == nil)
			continue
		}
		reader_close(reader)
		complete = true
	}
	testing.expect(t, complete)
}

@(test)
open_fails_cleanly :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	opened := false
	for n in 0 ..< 32 {
		short := Short{backing = context.allocator, left = n}
		r, ok := reader_open(fake_store(&f), "/home", {procedure = short_proc, data = &short})
		if ok {
			reader_close(r)
			opened = true
			break
		}
		testing.expect(t, r == nil)
	}
	testing.expect(t, opened)
}

// A journal repaired in place keeps its stamp: only a refresh reads it again,
// once, and a still damaged one stays unread until the next refresh.
@(test)
refresh_rereads_damage :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	run := fake_history(&f, 1, "answer")
	if !testing.expect(t, run != nil) {return}
	r := fake_opened(t, &f)
	if r == nil {return}
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)
	run.stamp, run.reason = 1, .Corrupt
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Damaged)
	testing.expect_value(t, f.journals, 2)
	// Still damaged: a refresh reads once, a poll does not.
	testing.expect_value(t, fake_read(r, full = true).status, appmodel.Read_Status.Damaged)
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Damaged)
	testing.expect_value(t, f.journals, 3)
	run.reason = .None // the stamp is unchanged
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Damaged)
	testing.expect_value(t, f.journals, 3)
	repaired := fake_read(r, full = true)
	testing.expect_value(t, repaired.status, appmodel.Read_Status.Published)
	if testing.expect(t, repaired.data != nil) {testing.expect_value(t, len(repaired.data.events), 6)}
	testing.expect_value(t, f.journals, 4)
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.journals, 4)

	// A refresh that meets a busy journal is still owed to the next poll.
	run.stamp, run.reason = 2, .Corrupt
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Damaged)
	run.reason = .Busy
	testing.expect_value(t, fake_read(r, full = true).status, appmodel.Read_Status.Unchanged)
	run.reason = .None
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)
	testing.expect_value(t, f.journals, 7)

	// A journal that cannot be read is no diagnosis: the feed keeps the refresh.
	run.reason = .IO
	testing.expect_value(t, fake_read(r, full = true).status, appmodel.Read_Status.Failed)
}

// ---- the native store --------------------------------------------------------

// The releases and reads of the native store over real files. Every release is
// made; the `refuse`th is reported as failed.
@(private = "file")
Watched :: struct {
	closes, refuse, failures: int,
	// The reads of one file: `early` EINTR, `prefix` bytes, `interrupts` EINTR,
	// then the rest.
	early, prefix, interrupts: int,
	scripted:           bool,
	taken:              int, // bytes read from the file
}

@(private = "file")
watched_close :: proc(user: rawptr, fd: i32) -> bool {
	w := (^Watched)(user)
	w.closes += 1
	if posix.close(posix.FD(fd)) != .OK {w.failures += 1}
	return w.closes != w.refuse
}

@(private = "file")
watched_read :: proc(user: rawptr, fd: i32, buf: []u8) -> (int, posix.Errno) {
	w := (^Watched)(user)
	part := buf
	if w.scripted {
		if w.early > 0 {
			w.early -= 1
			return -1, .EINTR
		}
		if w.taken < w.prefix {
			part = buf[:min(len(buf), w.prefix - w.taken)]
		} else if w.interrupts > 0 {
			w.interrupts -= 1
			return -1, .EINTR
		}
	}
	n, error := native_read(nil, fd, part)
	if n > 0 {w.taken += n}
	return n, error
}

@(private = "file")
SOURCE_TEXT :: "prefix-suffix"

@(test)
interrupted_reads_are_bounded :: proc(t: ^testing.T) {
	files: timelinefixture.Home
	if !testing.expect(t, timelinefixture.make_home(&files, SOURCE_TEXT), "no private home with run 1 below TMPDIR") {return}
	home := timelinefixture.home_path(&files) // lifetime: borrowed from files, for the whole case
	w: Watched
	calls := Calls{user = &w, close = watched_close, read = watched_read}
	store := native_store()
	store.user = &calls
	buf: [64]u8
	// The whole budget twice, with bytes between: progress starts it again.
	for interrupts in ([?]int{1, MAX_INTERRUPTS}) {
		w = {scripted = true, early = interrupts, prefix = 6, interrupts = interrupts}
		n, state := store.file(store.user, home, 1, "source", buf[:])
		testing.expect_value(t, state, File_State.Read)
		testing.expect_value(t, string(buf[:n]), SOURCE_TEXT)
		testing.expect_value(t, w.early + w.interrupts, 0)
		testing.expect_value(t, w.failures, 0)
	}
	w = {scripted = true, prefix = 6, interrupts = MAX_INTERRUPTS + 1}
	n, state := store.file(store.user, home, 1, "source", buf[:])
	testing.expect_value(t, state, File_State.Failed)
	testing.expect_value(t, n, 0)
	// The call that would have brought the rest was never made.
	testing.expect_value(t, w.taken, 6)
	testing.expect_value(t, w.failures, 0)
}

@(test)
refused_closes_give_nothing :: proc(t: ^testing.T) {
	files: timelinefixture.Home
	if !testing.expect(t, timelinefixture.make_home(&files, SOURCE_TEXT), "no private home with run 1 below TMPDIR") {return}
	home := timelinefixture.home_path(&files) // lifetime: borrowed from files, for the whole case
	w: Watched
	calls := Calls{user = &w, close = watched_close, read = watched_read}
	store := native_store()
	store.user = &calls
	nothing :: proc(ctx: rawptr, revision: u64, digest: runstore.Digest, record: ^rs.Record) {}
	buf: [64]u8

	// attempts[i]: the releases tried when the release i + 1 is refused, one for
	// each descriptor that was opened.
	stamp_attempts := [?]int{2, 3, 3}
	journal_attempts := [?]int{2, 2}
	file_attempts := [?]int{2, 4, 4, 4}
	for attempts, i in stamp_attempts {
		w = {refuse = i + 1}
		stamp, state := store.stamp(store.user, home, 1)
		testing.expect_value(t, state, File_State.Failed)
		testing.expect_value(t, stamp, Stamp{})
		testing.expect_value(t, w.closes, attempts)
		testing.expect_value(t, w.failures, 0)
	}
	for attempts, i in journal_attempts {
		w = {refuse = i + 1}
		header, reason := store.journal(store.user, home, 1, nothing, nil)
		testing.expect_value(t, reason, runstore.Reason.IO)
		testing.expect(t, header == rs.Header{})
		testing.expect_value(t, w.closes, attempts)
		testing.expect_value(t, w.failures, 0)
	}
	for attempts, i in file_attempts {
		w = {refuse = i + 1}
		n, state := store.file(store.user, home, 1, "source", buf[:])
		testing.expect_value(t, state, File_State.Failed)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, w.closes, attempts)
		testing.expect_value(t, w.failures, 0)
	}

	// Clean again, with one release for each descriptor.
	w = {}
	_, stamped := store.stamp(store.user, home, 1)
	testing.expect_value(t, stamped, File_State.Read)
	testing.expect_value(t, w.closes, len(stamp_attempts))
	testing.expect_value(t, w.failures, 0)
	w = {}
	header, reason := store.journal(store.user, home, 1, nothing, nil)
	testing.expect_value(t, reason, runstore.Reason.None)
	testing.expect_value(t, header.identity.run_id, u64(1))
	testing.expect_value(t, w.closes, len(journal_attempts))
	testing.expect_value(t, w.failures, 0)
	w = {}
	n, state := store.file(store.user, home, 1, "source", buf[:])
	testing.expect_value(t, state, File_State.Read)
	testing.expect_value(t, string(buf[:n]), SOURCE_TEXT)
	testing.expect_value(t, w.closes, len(file_attempts))
	testing.expect_value(t, w.failures, 0)

	// The reader commits nothing over a refused release: the stamp's three come
	// first, then the journal's two.
	r, ok := reader_open(store, home, context.allocator)
	if !testing.expect(t, ok) {return}
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	w = {}
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Published)
	kept := r.kept
	for refuse in 1 ..= 5 {
		w = {refuse = refuse}
		testing.expect_value(t, fake_read(r, full = true).status, appmodel.Read_Status.Failed)
		testing.expect_value(t, r.kept, kept)
		testing.expect_value(t, w.failures, 0)
	}
	w = {}
	testing.expect_value(t, fake_read(r, full = true).status, appmodel.Read_Status.Published)
	testing.expect_value(t, w.failures, 0)
}
