#+test
#+build darwin
package timeline_screen

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:testing"

import appmodel "../../appmodel"
import fr "../../flowrun"
import runhost "../../runhost"
import rs "../../runstate"
import runstore "../../runstore"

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
		delete(run.records)
		free(run)
	}
	delete(f.runs)
	for name, bytes in f.files {
		delete(name)
		delete(bytes)
	}
	delete(f.files)
}

fake_put :: proc(f: ^Fake, name: string, bytes: []u8) {
	if name in f.files {
		old_key, old_value := delete_key(&f.files, name)
		delete(old_key)
		delete(old_value)
	}
	copied := make([]u8, len(bytes))
	copy(copied, bytes)
	f.files[strings.clone(name)] = copied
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

// Two steps, attempts 1 and 2: step a from 0 to 10 ms, step q from 20 (issued
// at 10) to 3020 ms with output. ended false: q is still running.
fake_history :: proc(f: ^Fake, run: u64, output: string, ended := true, definition: [32]u8 = {}) -> ^Fake_Run {
	r := new(Fake_Run)
	r.header = {identity = {run_id = run, definition = definition}, start_ms = 1000}
	a, q := fake_key(run, 1, 1, definition), fake_key(run, 2, 2, definition)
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
		fake_put(f, string(name[:]), transmute([]u8)output)
	}
	f.runs[run] = r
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

fake_show :: proc(t: ^testing.T, r: ^Reader, run, attempt: u64) {
	key, ok := show_key(run, attempt)
	testing.expect(t, ok)
	testing.expect_value(t, reader_act(r, {verb = VERB_SHOW, key = key}), u8(0))
}

fake_opened :: proc(t: ^testing.T, f: ^Fake) -> ^Reader {
	r, ok := reader_open(fake_store(f), "/home", context.allocator)
	testing.expect(t, ok)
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
	r := fake_opened(t, &f)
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
	run.reason = .Ownership_Lost
	r := fake_opened(t, &f)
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
}

@(test)
failed_read_keeps_data :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	run := fake_history(&f, 1, "answer")
	r := fake_opened(t, &f)
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	first := fake_read(r)
	testing.expect_value(t, len(first.data.events), 6)
	run.stamp, run.reason, run.partial = 1, .Corrupt, 3
	got := fake_read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, problem_of(&got.problem), "The journal of run 1 is damaged.")
	testing.expect(t, got.data == nil)
	testing.expect_value(t, f.journals, 2)
	// The same damaged bytes are not read again.
	testing.expect_value(t, fake_read(r).status, appmodel.Read_Status.Failed)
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
	fake_history(&f, 1, "answer")
	r := fake_opened(t, &f)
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
	fake_history(&f, 1, "answer", definition = definition)
	fake_put(&f, "source", transmute([]u8)source)
	r := fake_opened(t, &f)
	defer reader_close(r)
	fake_show(t, r, 1, 0)
	got := fake_read(r)
	testing.expect_value(t, len(got.data.steps), 2)
	if len(got.data.steps) == 2 {
		testing.expect_value(t, got.data.steps[0], "a")
		testing.expect_value(t, got.data.steps[1], "q")
	}
	changed, _ := strings.replace(source, `"id":"r"`, `"id":"s"`, 1, context.temp_allocator)
	fake_put(&f, "source", transmute([]u8)changed)
	other := fake_opened(t, &f)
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
	state, lines := shown(t, &f, 2)
	testing.expect_value(t, state, Output_State.Shown)
	testing.expect_value(t, len(lines), 1)
	if len(lines) == 1 {testing.expect_value(t, lines[0], "answer")}

	name := runhost.result_name(fake_key(1, 2, 2), run.records[len(run.records) - 1].closed[0].output)
	wrong := [?]string{"answeR", "answer!"}
	for bytes in wrong {
		fake_put(&f, string(name[:]), transmute([]u8)bytes)
		state, lines = shown(t, &f, 2)
		testing.expectf(t, state == .Damaged, "%s: %v", bytes, state)
		testing.expect_value(t, len(lines), 0)
	}
	// The same attempt and phase can acquire a different final receipt.
	reader := fake_opened(t, &f)
	defer reader_close(reader)
	fake_show(t, reader, 1, 2)
	fake_put(&f, string(name[:]), transmute([]u8)string("answer"))
	first := fake_read(reader)
	testing.expect_value(t, first.data.output, Output_State.Shown)
	ref_b := rs.Ref{size = 6, hash = digest_of(transmute([]u8)string("second"))}
	run.records[len(run.records)-1].closed[0].output = ref_b
	run.stamp += 1
	missing := fake_read(reader)
	testing.expect_value(t, missing.data.output, Output_State.Not_Stored)
	testing.expect_value(t, len(missing.data.lines), 0)
	name_b := runhost.result_name(fake_key(1, 2, 2), ref_b)
	fake_put(&f, string(name_b[:]), transmute([]u8)string("second"))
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
	fake_put(&f, string(name_c[:]), transmute([]u8)string("third"))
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
	fake_history(&other, 1, string(bad[:]))
	state, lines = shown(t, &other, 2)
	testing.expect_value(t, state, Output_State.Damaged)
	testing.expect_value(t, len(lines), 0)
}

@(test)
live_clock :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	fake_history(&f, 1, "answer", ended = false)
	f.clock = 6000
	r := fake_opened(t, &f)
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
	defer reader_close(below)
	fake_show(t, below, 1, 0)
	testing.expect_value(t, fake_read(below).data.now, u64(20))

	other: Fake
	defer fake_done(&other)
	fake_history(&other, 1, "answer")
	other.clock = 6000
	ended := fake_opened(t, &other)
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
@(private = "file")
Short :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
short_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Short)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.left == 0 {return nil, .Out_Of_Memory}
		s.left -= 1
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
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
