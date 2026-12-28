#+build darwin
package researchcli

import kn "../knowledge"
import kc "../knowledgecli"
import kstore "../knowledge/store"
import sink "../knowledgesink"
import rs "../research"
import store "../research/store"
import wb "../workboard"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:sys/posix"

@(private)
Handover_Result :: enum u8 { Refused, Conflict, Busy, Indeterminate, Success }

@(private)
handover_problem :: proc(r: Handover_Result) -> string {
	switch r {
	case .Refused: return "research handover authorization refused"
	case .Conflict: return "research handover conflicts with existing evidence"
	case .Busy: return "research handover is busy"
	case .Indeterminate: return "research handover outcome is indeterminate"
	case .Success: return ""
	}
	return "research handover outcome is indeterminate"
}

@(private)
handover_source_error :: proc(e: kc.Handover_Error) -> Handover_Result {
	switch e {
	case .Refused: return .Refused
	case .Busy: return .Busy
	case .IO: return .Indeterminate
	case .None: return .Success
	}
	return .Indeterminate
}

@(private)
handover_store_error :: proc(e: store.Error) -> Handover_Result {
	#partial switch e {
	case .None: return .Success
	case .Busy: return .Busy
	case .Conflict, .Corrupt, .Invalid: return .Conflict
	case .Not_Found: return .Refused
	case: return .Indeterminate
	}
}

@(private)
handover_dir_matches :: proc(d: Dir) -> bool {
	fd := walk(d.path, true)
	if fd < 0 {return false}
	st: posix.stat_t
	same := posix.fstat(posix.FD(fd), &st) == .OK && d.device == u64(u32(st.st_dev)) && d.ino == u64(st.st_ino)
	closed := posix.close(posix.FD(fd)) == .OK
	return same && closed
}

@(private)
Handover :: struct {
	binding: ^Binding, // lifetime: process_main owns the binding through close
	storage: ^kstore.Store, // lifetime: close owns this descriptor through disclosure
	held: bool,
	subject: sink.Subject,
	captured: kc.Handover_Capture,
	a: mem.Allocator,
}

@(private)
handover_lock :: proc(h: ^Handover) -> Handover_Result {
	e := kc.handover_lock(h.storage.dir, true)
	h.held = e == .None
	return handover_source_error(e)
}

@(private)
handover_recheck :: proc(h: ^Handover) -> Handover_Result {
	if !h.held || !handover_dir_matches(h.binding.dirs[.Store]) {return .Refused}
	current, e := kc.handover_read_locked(h.storage.dir, h.binding.dirs[.Knowledge].path, h.subject, h.a)
	if e != .None {return handover_source_error(e)}
	if current != h.captured {return .Refused}
	return .Success
}

// Only the cut executable waits for a test driver at this boundary. A
// single-byte acknowledgement permits it to continue; EOF terminates the cut.
@(private)
handover_barrier :: proc(point: string) {
	when ODIN_TEST {
		if rival != nil {rival(point)}
	}
	if CUTS {
		target, found := os.lookup_env_alloc("RESEARCH_HANDOVER_BARRIER", context.temp_allocator)
		if !found || target != point {return}
		if !write_fd(2, point) || !write_fd(2, "\n") {os.exit(70)}
		ack: u8
		for {
			n := posix.read(0, &ack, 1)
			if n == 1 && ack == 1 {return}
			if n < 0 && posix.errno() == .EINTR {continue}
			os.exit(70)
		}
	}
}

@(private)
handover_next :: proc(storage: ^kstore.Store, a: mem.Allocator) -> (u64, u64, bool) {
	state, why := kstore.snapshot(storage, a)
	if why != .None {return 0, 0, false}
	defer kn.state_release(&state)
	note := next_note_id(&state, u64(max(i64)))
	ok := note != 0 && state.version != max(u64)
	return note, state.version, ok
}

@(private)
handover_image :: proc(h: ^Handover, plan: sink.Plan, tag: kn.Tag, prepared: string) -> sink.Image {
	state, why := kstore.snapshot(h.storage, h.a)
	if why != .None {return .Unknown}
	defer kn.state_release(&state)
	id := kn.Note_ID(plan.note)
	if kn.find_tomb(&state, id) >= 0 {return .Unknown}
	at := kn.find_note(&state, id)
	if at < 0 {return state.version == plan.version ? .Vacant_At_Version : .Unknown}
	note := &state.notes[at]
	if state.version <= plan.version || note.revision != 1 || note.provenance != .System ||
	   note.category != .Chat_Log || !note.read_only || !note.has_topic || note.topic != plan.subject.topic ||
	   note.library != plan.dest.library || note.notebook != plan.dest.notebook || note.markdown != prepared ||
	   ([32]u8)(kn.content_id_of(transmute([]u8)note.markdown)) != plan.digest ||
	   len(note.tags) != 1 || !kn.tag_equal(note.tags[0], tag) ||
	   kstore.verify(h.storage, &state, id, h.a) != .None {return .Unknown}
	return .Exact
}

@(private)
handover_publish :: proc(h: ^Handover, ref: rs.Thread_Ref, history: ^store.Snapshot,
                         body, prepared: string) -> (u64, Handover_Result) {
	root := h.binding.dirs[.Store].path
	if r := handover_recheck(h); r != .Success {return 0, r}
	logical, err := store.handover_get(root, h.subject, h.a)
	if err != .None {return 0, handover_store_error(err)}
	defer store.receipt_release(&logical, h.a)
	plan := sink.Plan{
		subject = h.subject, dest = kc.handover_destination(&h.captured), consent = h.captured.consent,
		revision = history.thread.revision, digest = ([32]u8)(kn.content_id_of(transmute([]u8)prepared)),
	}
	if logical.status == .Missing {
		if history.thread.status != .Open || history.thread.note_id != 0 || history.thread.pending || history.thread.failed {
			return 0, .Conflict
		}
		note, version, ok := handover_next(h.storage, h.a)
		if !ok {return 0, .Indeterminate}
		plan.note, plan.version = note, version
	} else {
		frozen, ok := sink.plan_parse(logical.input)
		if !ok {return 0, .Conflict}
		if frozen.subject != plan.subject || frozen.dest != plan.dest || frozen.consent != plan.consent {
			return 0, .Refused
		}
		if frozen.digest != plan.digest {return 0, .Conflict}
		// The store compares the frozen revision against Open or Closed state
		// under its transaction. A close committed since our history load can
		// therefore be observed using the same plan.
		plan = frozen
	}
	frame, tag_frame: sink.Frame
	if !sink.plan_frame(plan, &frame) {return 0, .Conflict}
	input := sink.view(&frame)
	ref_buf := ref
	key_buf: [80]u8
	key := store.handover_key(key_buf[:], h.subject.owner, string(ref_buf.bytes[:]))
	if !sink.invocation_frame(key, input, &tag_frame) {return 0, .Conflict}
	tag_hex: [64]u8
	tag := kn.Tag{.Custom, sink.TAG, rs.run_hex(sink.fingerprint(sink.view(&tag_frame)), &tag_hex)}
	if kn.tag_check(tag) != .None {return 0, .Conflict}
	call := new_ref()
	phase, admitted := store.handover_admit(root, input, call, h.a)
	if admitted != .None {return 0, handover_store_error(admitted)}
	cut("after_handover_claim")
	image := handover_image(h, plan, tag, prepared)
	decision := sink.decide(phase, image, h.held)
	if decision == .Arm {
		if e := store.handover_arm(root, input, call, h.a); e != .None {return 0, handover_store_error(e)}
		handover_barrier("handover_before_ingest")
		if r := handover_recheck(h); r != .Success {return 0, r}
		cut("before_handover_ingest")
		result := kstore.ingest(h.storage, plan.version, kn.System_Grant{trusted = true}, kn.Ingest{
			id = kn.Note_ID(plan.note), library = plan.dest.library, notebook = plan.dest.notebook,
			topic = plan.subject.topic, category = .Chat_Log, tags = {tag}, markdown = body,
		}, h.a)
		// Ingest unlocks the same open file description. Reacquire even when
		// its result was ambiguous, and revalidate before using any evidence.
		h.held = false
		handover_barrier("handover_after_ingest_unlock")
		if r := handover_lock(h); r != .Success {return 0, r}
		if r := handover_recheck(h); r != .Success {return 0, r}
		if result.reason != .None || !result.changed || result.id != kn.Note_ID(plan.note) {
			return 0, .Indeterminate
		}
		cut("after_handover_publish")
		image = handover_image(h, plan, tag, prepared)
		decision = sink.decide(.Sending, image, h.held)
	}
	if decision != .Record && decision != .Disclose {return 0, .Indeterminate}
	if !kc.handover_sync_image(h.storage.dir) {return 0, .Indeterminate}
	if r := handover_recheck(h); r != .Success {return 0, r}
	if e := store.handover_finish(root, input, call, now_ms(), h.a); e != .None {
		return 0, handover_store_error(e)
	}
	cut("after_handover_commit")
	handover_barrier("handover_after_commit")
	if e := store.handover_observe(root, input, call, h.a); e != .None {return 0, handover_store_error(e)}
	if r := handover_recheck(h); r != .Success {return 0, r}
	return plan.note, .Success
}

@(private)
close_handover :: proc(b: ^Binding, ref: rs.Thread_Ref, selection: sink.Selection, a := context.allocator) -> int {
	research, knowledge := b.dirs[.Store], b.dirs[.Knowledge]
	history, err := store.load(research.path, b.owner, ref, a)
	if err != .None {return fail(handover_problem(handover_store_error(err)))}
	defer store.snapshot_release(&history)
	canonical, valid := rs.topic_normalize(history.thread.topic)
	if !valid || wb.topic_string(&canonical) != history.thread.topic {return fail(handover_problem(.Refused))}
	id := ref
	h := Handover{binding = b, a = a, subject = {
		uid = u64(posix.geteuid()), owner = b.owner,
		research = {research.device, research.ino}, knowledge = {knowledge.device, knowledge.ino},
		ref = string(id.bytes[:]), topic = history.thread.topic, selection = selection,
	}}
	captured, grant := kc.handover_capture(knowledge.fd, knowledge.path, h.subject, a)
	if grant != .None {return fail(handover_problem(handover_source_error(grant)))}
	h.captured = captured
	handover_barrier("handover_after_capture")
	body, why := transcript(&history, ref, a)
	if why != "" {return fail(handover_problem(.Conflict))}
	defer delete(body, a)
	prepared, ok := redacted(body, a)
	if !ok {return fail(handover_problem(.Indeterminate))}
	defer delete(prepared, a)
	storage, opened := kstore.open(knowledge.fd, a)
	if opened != .None {return fail(handover_problem(.Refused))}
	h.storage = storage
	result := handover_lock(&h)
	printed := false
	if result == .Success {
		note, reason := handover_publish(&h, ref, &history, body, prepared)
		result = reason
		if result == .Success {
			line: [21]u8
			n := len(strconv.write_uint(line[:20], note, 10))
			line[n] = '\n'
			printed = write_fd(1, string(line[:n+1]))
		}
	}
	unlocked := !h.held || kc.handover_unlock(storage.dir)
	closed := kstore.close_checked(storage)
	if !unlocked || !closed {return fail(handover_problem(.Indeterminate))}
	if result != .Success {return fail(handover_problem(result))}
	return printed ? 0 : 1
}
