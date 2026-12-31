#+build darwin
// The reader behind the screen. It runs on the worker thread only and never
// writes: the journal is read by runstore.committed, which takes no lock.
package timeline_screen

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import flowplan "../../flowplan"
import fr "../../flowrun"
import execution "../../instanceexecution"
import knowledge "../../knowledge"
import markdown "markdown"
import runhost "../../runhost"
import rs "../../runstate"
import runstore "../../runstore"
import runtrace "trace"

@(private)
OUTPUT_BYTES :: fr.MAX_RESULT_BYTES + 1 // one more, so that a longer file is refused
// The run kind’s bound, including expansion, governs every Timeline result.
#assert(fr.MAX_RESULT_BYTES <= knowledge.MAX_MARKDOWN)
@(private)
MAX_RACES :: 5

// One journal read: the fold and the event rows.
@(private)
Slot :: struct {
	header: rs.Header,
	trace:  runtrace.Trace,
	events: [dynamic]Event_Line, // capacity rs.MAX_REVISION, never grows
}

@(private)
Published :: struct {
	valid, recorded: bool,
	instance:       appmodel.Instance_Run,
	run, attempt:    u64,
	stamp:           Stamp,
	second, ticket:  u64,
}

@(private)
Output_Key :: struct {
	valid, found, closed: bool,
	instance:             appmodel.Instance_Run,
	run, attempt:         u64,
	phase:                runtrace.Phase,
	result_key:           rs.Key,
	output:               rs.Ref,
}

Reader :: struct {
	store:            Store,
	hub:              ^appmodel.Hub, // borrowed through Source shutdown
	desktop:          ^appmodel.Desktop_Runtime, // borrowed by the Source
	instance:         appmodel.Instance_Run,
	instance_stamp:   appmodel.Desktop_Stamp,
	instance_fd:      posix.FD, // borrowed for one reader_read
	instance_phase:   execution.Phase,
	instance_attempt: u64,
	evidence:         Instance_Evidence,
	kept_evidence:    Instance_Evidence,
	home:             string, // lifetime: borrowed from Env, which outlives the hub
	allocator:        mem.Allocator,
	scratch:          virtual.Arena, // emptied at the start of each read
	names:            virtual.Arena, // the step names of names_run
	slots:            [2]^Slot, // lifetime: owned, freed in reader_close
	kept:             int, // the slot of the last good read
	output:           []u8, // lifetime: owned redacted cache, OUTPUT_BYTES long
	raw_output:       []u8, // lifetime: owned scratch, cleared after every load
	literals:         []string, // lifetime: registration borrowed through reader_close
	output_ticket:    u64,
	output_n:         int,
	output_state:     Output_State,
	output_key:       Output_Key,
	key:              u64, // what VERB_SHOW asked for
	announced:        bool,
	has:              bool, // the kept slot holds kept_run
	kept_run:         u64,
	kept_stamp:       Stamp,
	damaged_run:      u64, // 0: none
	damaged_stamp:    Stamp,
	races:            int, // in a row on the run of key, at most MAX_RACES
	names_run:        u64,
	names_definition: [32]u8,
	steps:            []string, // lifetime: names arena
	kinds:            []flowplan.Node_Kind, // lifetime: names arena
	published:        Published,
}

// Optional literal registrations must be immutable through reader_close.
reader_open :: proc(store: Store, home: string, a: mem.Allocator, literals: []string = nil) -> (^Reader, bool) {
	for literal in literals {
		if !knowledge.utf8_clean(literal, fr.MAX_RESULT_BYTES) {return nil, false}
	}
	r, err := new(Reader, a)
	if err != nil {return nil, false}
	r.store, r.home, r.allocator, r.literals = store, home, a, literals
	ok := virtual.arena_init_growing(&r.scratch) == nil && virtual.arena_init_growing(&r.names) == nil
	output, oerr := make([]u8, OUTPUT_BYTES, a)
	r.output = output
	ok = ok && oerr == nil
	if ok {
		raw_output, raw_err := make([]u8, OUTPUT_BYTES, a)
		r.raw_output = raw_output
		ok = raw_err == nil
	}
	for i in 0 ..< len(r.slots) {
		if !ok {break}
		slot, serr := new(Slot, a)
		if serr != nil {
			ok = false
			break
		}
		r.slots[i] = slot
		events, eerr := make([dynamic]Event_Line, 0, rs.MAX_REVISION, a)
		slot.events = events
		ok = eerr == nil
	}
	if !ok {
		reader_close(r)
		return nil, false
	}
	return r, true
}

// Accepts a partly built reader.
reader_close :: proc(r: ^Reader) {
	if r == nil {return}
	for slot in r.slots {
		if slot == nil {continue}
		delete(slot.events)
		free(slot, r.allocator)
	}
	if len(r.output) > 0 {mem.zero_explicit(raw_data(r.output), len(r.output))}
	if len(r.raw_output) > 0 {mem.zero_explicit(raw_data(r.raw_output), len(r.raw_output))}
	delete(r.output, r.allocator)
	delete(r.raw_output, r.allocator)
	virtual.arena_destroy(&r.scratch)
	virtual.arena_destroy(&r.names)
	free(r, r.allocator)
}

reader_act :: proc(r: ^Reader, action: appmodel.Action) -> u8 {
	if action.verb != VERB_SHOW {return appmodel.CODE_UNSUPPORTED}
	was, _ := show_parts(r.key)
	now, _ := show_parts(action.key)
	if r.instance.session != 0 {
		reset_instance(r, {}, {})
	}
	if now != was {r.races = 0}
	if r.key != action.key {clear_output(r)}
	r.key, r.output_ticket = action.key, action.ticket
	return 0
}

// A new exact identity invalidates every cache, even at the same session
// number and attempt. Attempt changes alone retain the verified journal.
@(private)
reset_instance :: proc(r: ^Reader, ref: appmodel.Instance_Run, stamp: appmodel.Desktop_Stamp) {
	if r.instance == ref && r.instance_stamp == stamp {return}
	r.instance, r.instance_stamp, r.key = ref, stamp, 0
	r.instance_attempt, r.evidence = 0, {}
	r.has, r.published.valid, r.races = false, false, 0
	r.damaged_run, r.names_run = 0, 0
	clear_output(r)
}

@(private)
stopped :: proc(stop: ^appservice.Signal) -> bool {
	return stop != nil && appservice.signal_stopped(stop)
}

@(private)
no_memory :: proc(problem: ^appmodel.Problem) -> appmodel.Read_Status {
	appmodel.problem_set(problem, "Not enough memory.")
	return .Failed
}

@(private)
failed_run :: proc(problem: ^appmodel.Problem, format: string, run: u64) -> appmodel.Read_Status {
	text: [appmodel.MAX_PROBLEM]u8
	appmodel.problem_set(problem, fmt.bprintf(text[:], format, run))
	return .Failed
}

@(private)
cannot_read :: proc(problem: ^appmodel.Problem, run: u64) -> appmodel.Read_Status {
	return failed_run(problem, "Run %d cannot be read.", run)
}

@(private)
damaged :: proc(problem: ^appmodel.Problem, run: u64) -> appmodel.Read_Status {
	_ = failed_run(problem, "The journal of run %d is damaged.", run)
	return .Damaged
}

// Offset of the clock while the run is open, never before the last record. A
// clock below the start (the machine started again) gives the last record.
@(private)
now_of :: proc(r: ^Reader, slot: ^Slot) -> u64 {
	if !runtrace.trace_open(&slot.trace) {return slot.trace.last}
	now := r.store.now_ms(r.store.user)
	offset := now - slot.header.start_ms if now >= slot.header.start_ms else 0
	return max(offset, slot.trace.last)
}

@(private)
publish_missing :: proc(r: ^Reader, run, attempt: u64, full: bool, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	// A journal can return with the same stamp but different contents.
	r.has = false
	clear_output(r)
	if r.damaged_run == run {r.damaged_run = 0}
	if !full && r.published.valid && !r.published.recorded && r.published.run == run &&
	   r.published.instance == r.instance && (r.instance.session == 0 ||
	   (r.published.attempt == attempt && r.published.ticket == r.output_ticket)) {return .Unchanged}
	data, ok := appmodel.draft_new(draft, Data)
	if !ok {return no_memory(problem)}
	data^ = {run = run, attempt = attempt, instance = r.instance, stamp = r.instance_stamp,
	         output_ticket = r.output_ticket}
	r.published = {valid = true, run = run, attempt = attempt, instance = r.instance, ticket = r.output_ticket}
	r.announced = true
	return .Published
}

// The journal calls this for every validated frame. It writes only into the
// scratch slot and does not allocate: the event array has its full capacity.
@(private)
observe :: proc(ctx: rawptr, revision: u64, digest: runstore.Digest, record: ^rs.Record) {
	slot := (^Slot)(ctx)
	if record == nil {return} // revision 1 is the header
	if len(slot.events) >= rs.MAX_REVISION {
		slot.trace.bad = true
		return
	}
	at := runtrace.trace_add(&slot.trace, record)
	line := Event_Line{row = runhost.event_row_of(revision, record), at = at}
	if line.row.has_key {line.step = record.event.key.ticket.step}
	// safety: below the reserved capacity, so this append cannot allocate or fail.
	append(&slot.events, line)
}

// Reads the journal of run into the scratch slot and keeps it only if it
// validated completely. done false: the caller returns status.
@(private)
read_journal :: proc(r: ^Reader, run, attempt: u64, stamp: Stamp, races: int, full: bool, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> (status: appmodel.Read_Status, done: bool) {
	slot := r.slots[1 - r.kept]
	clear(&slot.events)
	// The start is in the header, which arrives after the records.
	runtrace.trace_begin(&slot.trace, 0)
	header: rs.Header
	reason: runstore.Reason
	if r.instance.session != 0 {
		header, reason = instance_journal(r, slot)
	} else {
		header, reason = r.store.journal(r.store.user, r.home, run, observe, slot)
	}
	#partial switch reason {
	case .None:
	case .Ownership_Lost, .Stale, .Busy:
		if r.instance.session != 0 {return selection_unreadable(r, problem, run), false}
		r.races = min(races + 1, MAX_RACES)
		if r.races < MAX_RACES {return .Unchanged, false}
		return failed_run(problem, "Run %d changes too fast to read.", run), false
	case .Missing:
		return publish_missing(r, run, attempt, full, draft, problem), false
	case .Bad_Result:
		if r.instance.session != 0 {return journal_damaged(r, problem, run), false}
		return cannot_read(problem, run), false
	case .Corrupt, .Identity_Mismatch, .Incomplete:
		r.damaged_run, r.damaged_stamp = run, stamp
		return journal_damaged(r, problem, run), false
	case:
		return selection_unreadable(r, problem, run), false
	}
	if slot.trace.bad {
		r.damaged_run, r.damaged_stamp = run, stamp
		return journal_damaged(r, problem, run), false
	}
	runtrace.trace_rebase(&slot.trace, header.start_ms)
	for &line in slot.events {
		line.at = line.at - header.start_ms if line.at >= header.start_ms else 0
	}
	slot.header = header
	r.kept = 1 - r.kept
	// stamp was taken before the read, so a change during it is seen next time.
	r.has, r.kept_run, r.kept_stamp = true, run, stamp
	r.kept_evidence = r.evidence
	if r.damaged_run == run {r.damaged_run = 0}
	return .Published, true
}

@(private)
clear_output :: proc(r: ^Reader) {
	if r.output_n > 0 {mem.zero_explicit(raw_data(r.output), r.output_n)}
	r.output_n, r.output_state, r.output_key = 0, .None, {}
}

// Match the longest registered literal at each byte. The bounded work
// buffer holds only this pass and is cleared by the caller.
@(private)
replace_literals :: proc(text: string, literals: []string, dst: []u8) -> (int, bool) {
	n, i := 0, 0
	for i < len(text) {
		longest := 0
		for literal in literals {
			if len(literal) > longest && strings.has_prefix(text[i:], literal) {longest = len(literal)}
		}
		if longest > 0 {
			if len(knowledge.REDACTED) > len(dst) - n {return 0, false}
			n += copy(dst[n:], knowledge.REDACTED)
			i += longest
		} else {
			if n == len(dst) {return 0, false}
			dst[n] = text[i]
			n += 1
			i += 1
		}
	}
	return n, true
}

@(private)
prepare_output :: proc(r: ^Reader, n, limit: int) -> bool {
	text := string(r.raw_output[:n])
	if len(r.literals) > 0 {
		count, ok := replace_literals(text, r.literals, r.output[:limit])
		if !ok {
			mem.zero_explicit(raw_data(r.output), limit)
			return false
		}
		text = string(r.output[:count])
	}
	prepared, why := knowledge.markdown_prepare(text, r.allocator)
	// The temporary literal pass may still contain synthetic tokens.
	if len(r.literals) > 0 {mem.zero_explicit(raw_data(r.output), limit)}
	if why != .None {return false}
	defer {
		if len(prepared) > 0 {mem.zero_explicit(raw_data(prepared), len(prepared))}
		knowledge.drop(prepared, r.allocator)
	}
	if len(prepared) > limit {return false}
	for literal in r.literals {
		if literal != "" && strings.contains(prepared, literal) {return false}
	}
	r.output_n = copy(r.output, prepared)
	return true
}

// Output of the selected attempt, shown only if its size and digest are those
// of the receipt.
@(private)
load_output :: proc(r: ^Reader, run: u64, header: rs.Header, entry: runtrace.Attempt) -> Output_State {
	if !entry.closed {return .Pending}
	kind: flowplan.Node_Kind
	known := int(entry.ticket.step) < len(r.kinds)
	if known {kind = r.kinds[entry.ticket.step]}
	if entry.output.size == 0 || (known && (kind == .Literal || kind == .Pass || kind == .Fail)) {
		return .Not_Stored
	}
	// The engine's bound for the kind, whose tag is the plan's. Without a name of the kind, the widest one
	// its wave allows.
	limit := fr.result_limit(fr.Node_Kind(kind), entry.ticket.wave) if known else
	         (fr.MAX_TEXT_BYTES if entry.ticket.wave != 0 else fr.MAX_RESULT_BYTES)
	name := runhost.result_name(rs.Key{identity = header.identity, ticket = entry.ticket, attempt = entry.attempt}, entry.output)
	// A receipt beyond the bound is refused before anything is read.
	if u64(entry.output.size) > u64(limit) {return .Damaged}
	defer mem.zero_explicit(raw_data(r.raw_output), limit + 1)
	n, state := selection_file(r, run, string(name[:]), r.raw_output[:limit + 1])
	switch state {
	case .Missing: return .Damaged if known else .Not_Stored
	case .Refused: return .Damaged
	case .Failed: return .Unreadable
	case .Read:
	}
	if n < 0 || n > limit || n != int(entry.output.size) {return .Damaged}
	digest: [32]u8
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, r.raw_output[:n])
	sha2.final(&hash, digest[:])
	trusted := digest == entry.output.hash
	when MUTANT == "trust_output" {trusted = true}
	if !trusted {return .Damaged}
	if !fr.text_ok(r.raw_output[:n], limit) {return .Damaged}
	if !prepare_output(r, n, limit) {return .Withheld}
	return .Shown
}

@(private)
refresh_output :: proc(r: ^Reader, run, attempt: u64, full: bool) {
	slot := r.slots[r.kept]
	entry: runtrace.Attempt
	found := false
	if attempt != 0 {
		for e in slot.trace.entries[:slot.trace.count] {
			if e.attempt == attempt {
				entry, found = e, true
				break
			}
		}
	}
	want := Output_Key{valid = true, found = found, closed = entry.closed, run = run, attempt = attempt, instance = r.instance, phase = entry.phase,
		result_key = {identity = slot.header.identity, ticket = entry.ticket, attempt = entry.attempt}, output = entry.output}
	if !full && r.output_key == want {return}
	clear_output(r)
	r.output_state = load_output(r, run, slot.header, entry) if found else .None
	r.output_key = want
}

// Copies the kept slot, the names and the output into the draft. The published
// marker moves only when the whole snapshot exists.
@(private)
publish :: proc(r: ^Reader, run, attempt: u64, stamp: Stamp, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	slot := r.slots[r.kept]
	trace := &slot.trace
	a := draft.allocator
	data, ok := appmodel.draft_new(draft, Data)
	if !ok {return no_memory(problem)}
	order, oerr := make([]runtrace.Attempt, trace.count, virtual.arena_allocator(&r.scratch))
	rows, rerr := make([]Step_Row, trace.count, a)
	events, everr := make([]Event_Line, len(slot.events), a)
	steps, serr := make([]string, len(r.steps), a)
	if oerr != nil || rerr != nil || everr != nil || serr != nil {return no_memory(problem)}
	copy(order, trace.entries[:trace.count])
	runtrace.trace_order(order)
	ordinals: [runtrace.MAX_TICKETS + 1]u32
	step_count := 0
	for e, i in order {
		// trace_add refuses a serial outside 1 to MAX_TICKETS.
		ordinals[e.ticket.serial] += 1
		rows[i] = {entry = e, ordinal = ordinals[e.ticket.serial]}
		if rows[i].ordinal == 1 {step_count += 1}
	}
	copy(events, slot.events[:])
	for name, i in r.steps {
		copied, cerr := strings.clone(name, a)
		if cerr != nil {return no_memory(problem)}
		steps[i] = copied
	}
	lines: []string
	styles: []markdown.Style
	if r.output_state == .Shown {
		wrapped, row_styles, fits := wrap_markdown(string(r.output[:r.output_n]), a)
		if !fits {return no_memory(problem)}
		lines, styles = wrapped, row_styles
	}
	now := now_of(r, slot)
	data^ = {
		run      = run,
		instance = r.instance,
		stamp    = r.instance_stamp,
		attempt  = attempt,
		recorded = true,
		revision = trace.revision,
		ending   = trace.ending,
		open     = runtrace.trace_open(trace),
		now      = now,
		attempts = rows,
		omitted  = trace.omitted,
		step_count = step_count,
		steps    = steps,
		events   = events,
		output   = r.output_state,
		lines    = lines,
		styles   = styles,
		output_ticket = r.output_ticket,
		output_key = r.output_key,
	}
	r.published = {
		valid = true, recorded = true, run = run, attempt = attempt, instance = r.instance,
		stamp = stamp, second = now / 1000, ticket = r.output_ticket,
	}
	r.announced = true
	return .Published
}

reader_read :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	status: appmodel.Read_Status
	if r.instance.session != 0 {
		status = read_instance(r, full, stop, draft, problem)
	} else {
		status = read_selection(r, full, stop, draft, problem)
	}
	if status == .Failed || status == .Damaged {
		// The hub retains the previous snapshot on failure. A retained result
		// must not be revealed by an Unchanged read after that failure.
		if r.published.attempt != 0 || r.instance.session != 0 {r.published.valid = false}
		if r.instance.session != 0 {r.has = false}
		clear_output(r)
	}
	return status
}

@(private)
read_selection :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	run, attempt := show_parts(r.key)
	if r.instance.session != 0 {run, attempt = r.instance.session, r.instance_attempt}
	// Only a race carries the count of races on: any other result ends it.
	races := r.races
	r.races = 0
	if run == 0 {
		// Paused. The first, empty snapshot tells the screen that the source is open.
		if r.announced {return .Unchanged}
		data, ok := appmodel.draft_new(draft, Data)
		if !ok {return no_memory(problem)}
		data^ = {}
		r.announced = true
		return .Published
	}
	free_all(virtual.arena_allocator(&r.scratch))
	if stopped(stop) {return .Unchanged}
	// Before the read, so that a change during it is seen next time.
	stamp: Stamp
	state: File_State
	if r.instance.session != 0 {
		stamp, state = instance_stamp(r)
	} else {
		stamp, state = r.store.stamp(r.store.user, r.home, run)
	}
	switch state {
	case .Missing: return publish_missing(r, run, attempt, full, draft, problem)
	case .Refused, .Failed: return selection_unreadable(r, problem, run)
	case .Read:
	}
	reread := false
	when MUTANT == "reread" {
		reread = true
	}
	// A refresh looks once more: a repair can keep the stamp. A read that does not
	// finish, by a race or a stop, is still owed to the next poll.
	if full && r.damaged_run == run {r.damaged_run, r.has = 0, false}
	// The same bytes cannot become good, so they are not read again.
	if r.instance.session == 0 && r.damaged_run == run && r.damaged_stamp == stamp {return damaged(problem, run)}
	need := full || reread || !r.has || r.kept_run != run || r.kept_stamp != stamp ||
	        r.kept_evidence != r.evidence
	if !need {
		same := r.published.valid && r.published.recorded && r.published.run == run &&
		        r.published.instance == r.instance && r.published.attempt == attempt && r.published.stamp == stamp &&
		        ((attempt == 0 && r.instance.session == 0) || r.published.ticket == r.output_ticket)
		if same {
			slot := r.slots[r.kept]
			if !runtrace.trace_open(&slot.trace) {return .Unchanged}
			if now_of(r, slot) / 1000 == r.published.second {return .Unchanged}
		}
	} else {
		status, done := read_journal(r, run, attempt, stamp, races, full, draft, problem)
		if !done {return status}
	}
	slot := r.slots[r.kept]
	if r.names_run != run || r.names_definition != slot.header.identity.definition {
		if stopped(stop) {return .Unchanged}
		read_names(r, run, slot.header.identity.definition)
		r.names_run, r.names_definition = run, slot.header.identity.definition
		r.output_key = {}
	}
	if stopped(stop) {return .Unchanged}
	refresh_output(r, run, attempt, full)
	return publish(r, run, attempt, stamp, draft, problem)
}
