package retrieval

// One search session bound to one live workboard store and one grant source.
// Calls are serialized by the host; a re-entrant call from a callback reports
// Unavailable. The session owns the live Hako handle, the watermark and a
// bounded amount of build state. See contract.md for lifetimes and budgets.

import "core:mem"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"
import hako "../../vendor/hako/search"
import wb "../workboard"
import board "../workboard/store"

Session :: struct {
	allocator:    mem.Allocator,
	store:        ^board.Store,
	source:       Source,
	incarnation:  u64,
	machine:      Machine,
	live:         ^hako.Index,
	cancel:       bool, // atomic
	busy:         bool,
	principal_set: bool,
	principal:    u64,
	seen_epoch:   u64,
	seen_version: u64,
}

@(private)
next_incarnation: u64

// Open binds the host-lent store and source until close. The first refresh
// builds the view; a new session never inherits anything from an old one.
open :: proc(store_handle: ^board.Store, source: Source, allocator := context.allocator) -> (s: ^Session, f: Failure) {
	if store_handle == nil || source.read_grant == nil || source.enter == nil || source.leave == nil {return nil, .Invalid}
	inc: u64
	for {
		cur := sync.atomic_load(&next_incarnation)
		if cur == max(u64) {return nil, .Source}
		if _, ok := sync.atomic_compare_exchange_strong(&next_incarnation, cur, cur + 1); ok {
			inc = cur + 1
			break
		}
	}
	made, err := new(Session, allocator)
	if err != .None {return nil, .Allocation}
	made^ = Session{allocator = allocator, store = store_handle, source = source, incarnation = inc}
	return made, .None
}

// Close consumes the session: Hako handle, watermark and session memory are
// released. Results already returned stay valid. The store and source belong
// to the host.
close :: proc(s: ^Session) {
	if s == nil {return}
	context.allocator = s.allocator
	if s.live != nil {hako.close(s.live)}
	machine_release(&s.machine)
	allocator := s.allocator
	free(s, allocator)
}

// Ask the current or next build to stop. Safe from another thread.
request_interrupt :: proc(s: ^Session) {
	sync.atomic_store(&s.cancel, true)
}

@(private)
cancelled :: proc(s: ^Session) -> bool {
	if sync.atomic_load(&s.cancel) {return true}
	return s.source.interrupted != nil && s.source.interrupted(s.source.data)
}

view_valid :: proc(v: View) -> bool {
	if v.kinds == {} {return false}
	if t, ok := v.topic.?; ok && !wb.topic_valid(t) {return false}
	return true
}

// --- generation capture ----------------------------------------------------

// Read the grant and a committed snapshot while the host guard is held by the
// caller. The snapshot is returned for the caller to release.
@(private)
capture_locked :: proc(s: ^Session, view: View) -> (gen: Generation, snap: wb.State, f: Failure) {
	raw, ok := s.source.read_grant(s.source.data, s.allocator)
	if !ok {return {}, {}, .Source}
	defer grant_release(&raw)
	if !grant_valid(&raw) || raw.principal == 0 || raw.epoch == max(u64) {return {}, {}, .Source}
	if cv := capture_verdict(&raw); cv != .None {return {}, {}, cv}
	if s.principal_set && (raw.principal != s.principal || raw.epoch < s.seen_epoch) {return {}, {}, .Source}
	if s.machine.published && raw.epoch == s.machine.mark.grant.epoch && !grant_equal(&raw, &s.machine.mark.grant) {
		return {}, {}, .Source // epoch reuse with different permissions
	}
	owned, cloned := grant_clone(&raw, s.allocator)
	if !cloned {return {}, {}, .Allocation}
	state, why := board.snapshot(s.store, s.allocator)
	if why != .None {
		grant_release(&owned)
		if why == .Out_Of_Memory {return {}, {}, .Allocation}
		return {}, {}, .Source
	}
	if state.version < s.seen_version || state.version == max(u64) {
		grant_release(&owned)
		wb.state_release(&state)
		return {}, {}, .Source // rollback or counter wrap
	}
	s.principal_set, s.principal = true, raw.principal
	s.seen_epoch, s.seen_version = raw.epoch, state.version
	return Generation{incarnation = s.incarnation, version = state.version, grant = owned, view = view}, state, .None
}

@(private)
capture :: proc(s: ^Session, view: View) -> (gen: Generation, snap: wb.State, f: Failure) {
	s.source.enter(s.source.data)
	defer s.source.leave(s.source.data)
	return capture_locked(s, view)
}

// --- build -------------------------------------------------------------------

@(private)
make_id :: proc(prefix: u8, n: u64) -> [1 + ID_DIGITS]u8 {
	out: [1 + ID_DIGITS]u8
	out[0] = prefix
	v := n
	for i := ID_DIGITS; i >= 1; i -= 1 {
		out[i] = u8('0' + v % 10)
		v /= 10
	}
	return out
}

@(private)
parse_id :: proc(id: string) -> (prefix: u8, n: u64, ok: bool) {
	if len(id) != 1 + ID_DIGITS {return 0, 0, false}
	for i in 1 ..= ID_DIGITS {
		if id[i] < '0' || id[i] > '9' {return 0, 0, false}
		n = n * 10 + u64(id[i] - '0')
	}
	return id[0], n, true
}

@(private)
engine_failure :: proc(e: hako.Error) -> Failure {
	#partial switch e {
	case .None: return .None
	case .Allocation: return .Allocation
	}
	return .Engine
}

// Index one field as the selected representation, upsert, free the scratch.
@(private)
put_row :: proc(s: ^Session, idx: ^hako.Index, view: View, prefix: u8, id: u64, text: string, is_title: bool) -> Failure {
	key_id := make_id(prefix, id)
	field := text
	encoded: string
	if view.mode == .Literal {
		ok: bool
		encoded, ok = encode_literal(text, s.allocator)
		if !ok {return .Allocation}
		field = encoded
	}
	defer if view.mode == .Literal {delete(encoded, s.allocator)}
	rec := hako.Record{key = {scope = HAKO_SCOPE, kind = .Document, id = string(key_id[:])}}
	if is_title {rec.title = field} else {rec.body = field}
	return engine_failure(hako.upsert(idx, rec))
}

// Stage a fresh private index for exactly this view and grant. Checked upserts
// in identifier order, tasks first. On any failure the staged index is closed.
@(private)
build_index :: proc(s: ^Session, grant: ^Grant, view: View, snap: ^wb.State) -> (idx: ^hako.Index, f: Failure) {
	context.allocator = s.allocator
	made, herr := hako.open_memory()
	if herr != .None {return nil, engine_failure(herr)}
	for &t in snap.tasks {
		if cancelled(s) {
			f = .Interrupted
			break
		}
		if !task_indexed(grant, view, &t) {continue}
		if f = put_row(s, made, view, 't', u64(t.id), t.title, true); f != .None {break}
	}
	if f == .None && .Comment in view.kinds {
		for &c in snap.comments {
			if cancelled(s) {
				f = .Interrupted
				break
			}
			at := wb.find_task(snap, c.task)
			if at < 0 {continue}
			if !comment_readable(grant, task_readable(grant, view, &snap.tasks[at]), &c) {continue}
			if f = put_row(s, made, view, 'c', u64(c.id), c.body, false); f != .None {break}
		}
	}
	if f != .None {
		hako.close(made)
		return nil, f
	}
	return made, .None
}

// Build and atomically publish the view. Any failure leaves the previous live
// handle and watermark untouched; nothing is retried.
refresh :: proc(s: ^Session, view: View) -> Failure {
	if s.busy {return .Unavailable}
	s.busy = true
	defer s.busy = false
	if !view_valid(view) {return .Invalid}
	attempt, began := machine_begin(&s.machine)
	if !began {return .Source}
	sync.atomic_store(&s.cancel, false)

	built, snap, f := capture(s, view)
	if f != .None {return f}
	staged, bf := build_index(s, &built.grant, view, &snap)
	wb.state_release(&snap)
	if bf != .None {
		generation_release(&built)
		if bf == .Interrupted {machine_interrupt(&s.machine)}
		return bf
	}

	s.source.enter(s.source.data)
	defer s.source.leave(s.source.data)
	fresh, fsnap, ff := capture_locked(s, view)
	if ff == .None {wb.state_release(&fsnap)}
	if ff != .None {
		hako.close(staged)
		generation_release(&built)
		return ff
	}
	verdict := publish_verdict(&s.machine, attempt, true, &built, &fresh, cancelled(s))
	generation_release(&fresh)
	if verdict != .None {
		context.allocator = s.allocator
		hako.close(staged)
		generation_release(&built)
		return verdict
	}
	// Handle and watermark change together.
	old := s.live
	s.live = staged
	machine_commit(&s.machine, &built)
	if old != nil {
		context.allocator = s.allocator
		hako.close(old)
	}
	return .None
}

// --- search ------------------------------------------------------------------

@(private)
trim_query :: proc(text: string) -> (string, bool) {
	if len(text) > MAX_QUERY_BYTES || !utf8.valid_string(text) {return "", false}
	for i in 0 ..< len(text) {
		if text[i] == 0 {return "", false}
	}
	trimmed := strings.trim_space(text)
	return trimmed, len(trimmed) > 0
}

// Search the published view. Authority, grant and view are checked before the
// query and again under the host guard together with preparing the owned
// output, so a returned result is exactly the published generation.
search :: proc(s: ^Session, view: View, text: string, limit: int, allocator := context.allocator) -> (res: Results, f: Failure) {
	if s.busy {return {}, .Unavailable}
	s.busy = true
	defer s.busy = false
	if !view_valid(view) || limit < MIN_LIMIT || limit > MAX_LIMIT {return {}, .Invalid}
	trimmed, ok := trim_query(text)
	if !ok {return {}, .Invalid}
	if !s.machine.published || !view_equal(s.machine.mark.view, view) {return {}, .Unavailable}

	// Freshness before querying.
	pre, psnap, pf := capture(s, view)
	if pf != .None {return {}, pf}
	wb.state_release(&psnap)
	pv := return_verdict(&s.machine, &pre)
	generation_release(&pre)
	if pv != .None {return {}, pv}

	query_text := trimmed
	encoded: string
	if view.mode == .Literal {
		enc, eok := encode_literal(trimmed, s.allocator)
		if !eok {return {}, .Allocation}
		encoded = enc
		query_text = enc
	}
	defer if view.mode == .Literal {delete(encoded, s.allocator)}

	context.allocator = s.allocator
	hits, herr := hako.query(s.live, hako.Query{scope = HAKO_SCOPE, kind = .Document, text = query_text, relaxed = false, limit = limit})
	if herr != .None {
		if herr != .Allocation {retire(s)}
		return {}, engine_failure(herr)
	}
	defer hako.free_hits(hits)

	// Freshness again, together with owned output, under the guard.
	s.source.enter(s.source.data)
	defer s.source.leave(s.source.data)
	fresh, fsnap, ff := capture_locked(s, view)
	if ff != .None {return {}, ff}
	defer wb.state_release(&fsnap)
	defer generation_release(&fresh)
	res, f = hydrate(&fsnap, view, hits, allocator)
	if f != .None {return {}, f}
	if v := return_verdict(&s.machine, &fresh); v != .None {
		results_release(&res)
		return {}, v
	}
	return res, .None
}

// A handle that reported an engine failure is no longer trusted: close it and
// drop the watermark so later searches report Unavailable until a new refresh.
@(private)
retire :: proc(s: ^Session) {
	context.allocator = s.allocator
	if s.live != nil {hako.close(s.live)}
	s.live = nil
	if s.machine.published {generation_release(&s.machine.mark)}
	s.machine.published = false
}

@(private)
hydrate :: proc(snap: ^wb.State, view: View, hits: []hako.Hit, allocator: mem.Allocator) -> (res: Results, f: Failure) {
	list, err := make([]Hit, len(hits), allocator)
	if err != .None {return {}, .Allocation}
	res = Results{allocator = allocator, hits = list}
	for h, i in hits {
		prefix, n, pok := parse_id(h.record.key.id)
		if !pok {
			results_release(&res)
			return {}, .Engine
		}
		out := Hit{version = snap.version, rank = i + 1, stage = h.stage, score = h.score}
		text, title_src: string
		switch prefix {
		case 't':
			at := wb.find_task(snap, wb.Task_ID(n))
			if at < 0 {
				results_release(&res)
				return {}, .Source
			}
			out.kind, out.task = .Task, snap.tasks[at].id
			title_src = snap.tasks[at].title
			text = title_src
		case 'c':
			ci := wb.find_comment(snap, wb.Comment_ID(n))
			if ci < 0 {
				results_release(&res)
				return {}, .Source
			}
			ti := wb.find_task(snap, snap.comments[ci].task)
			if ti < 0 {
				results_release(&res)
				return {}, .Source
			}
			out.kind, out.task, out.comment = .Comment, snap.tasks[ti].id, snap.comments[ci].id
			title_src = snap.tasks[ti].title
			text = snap.comments[ci].body
		case:
			results_release(&res)
			return {}, .Engine
		}
		start, length := match_range(h, text, view.mode)
		ok1, ok2: bool
		out.title, ok1 = bounded_prefix(title_src, DISPLAY_SCALARS, allocator)
		res.hits[i] = out
		if !ok1 {
			results_release(&res)
			return {}, .Allocation
		}
		res.hits[i].snippet, ok2 = window_text(text, start, length, DISPLAY_SCALARS, allocator)
		if !ok2 {
			results_release(&res)
			return {}, .Allocation
		}
	}
	return res, .None
}

// First matched span as scalar start and length within the original text.
@(private)
match_range :: proc(h: hako.Hit, text: string, mode: Match_Mode) -> (start, length: int) {
	for sp in h.spans {
		if !sp.is_match {continue}
		if mode == .Literal {
			// Encoded offsets map back by scalar index: seven bytes per scalar.
			return sp.start / CODE_BYTES, (sp.end - sp.start) / CODE_BYTES
		}
		lo := min(sp.start, len(text))
		hi := min(sp.end, len(text))
		return scalar_count(text[:lo]), scalar_count(text[lo:hi])
	}
	return 0, 0
}
