#+build darwin
package searchcli

// One read transaction and one ranking. Both stores are walked, locked
// (shared, board then notes) and pinned, snapshotted and authorized; the
// eligible rows are projected into ONE in-memory Hako index; a single query
// yields the global order; the output is staged privately and published only
// if every requested source is still identical. Nothing is written.

import "core:mem"
import "core:sync"
import "core:sys/posix"
import hako "../../vendor/hako/search"
import kn "../knowledge"
import kstore "../knowledge/store"
import rt "../retrieval"
import si "../searchindex"
import tm "../topicmemory"
import tp "../topics"
import wb "../workboard"
import board "../workboard/store"

HAKO_SCOPE :: "noko-search"
BOARD_IMAGE :: board.IMAGE_NAME
NOTES_IMAGE :: kstore.IMAGE_NAME

// Points where a test harness may interleave a real writer or revoke.
Phase :: enum u8 {
	Locked, // both sources locked and pinned
	Captured, // snapshots and authority captured
	Built, // index built, before the query
	Before_Publish, // output staged, before the final recheck
}

// What the host currently grants. The CLI owner policy derives it from the
// snapshot; an API host may supply a narrower one. Never filled in later.
Authority :: struct {
	allocator: mem.Allocator,
	active:    bool,
	principal: u64,
	epoch:     u64, // monotone, never reused for a changed set
	board:     rt.Grant, // topics, tasks and comments the search may see
	ops:       kn.Operations, // note operations; content needs Read_Content
}

authority_release :: proc(a: ^Authority) {
	rt.grant_release(&a.board)
	a^ = {}
}

authority_equal :: proc(a, b: ^Authority) -> bool {
	if a.active != b.active || a.principal != b.principal || a.epoch != b.epoch || a.ops != b.ops {return false}
	return rt.grant_equal(&a.board, &b.board)
}

Host :: struct {
	bindings:    Bindings,
	quota:       int, // zero selects DEFAULT_QUOTA
	data:        rawptr,
	// Optional. Called once at capture and once in the final recheck with the
	// current board snapshot (nil when the board is not requested).
	authority:   proc(data: rawptr, state: ^wb.State, allocator: mem.Allocator) -> (Authority, bool),
	phase:       proc(data: rawptr, p: Phase),
	interrupted: proc(data: rawptr) -> bool,
	cancel:      ^bool, // optional atomic cancellation flag
	// Optional test hook of the explicit index actions. True fails at that
	// point and leaves the files as a crash would.
	index_fail:  proc(data: rawptr, p: si.Phase) -> bool,
	// A supplied Host must independently authorize each topic-memory scope.
	topic_memory_allows: proc(data: rawptr, key: tp.Key, action: tm.Action, origin: tm.Origin) -> bool,
	topic_memory_redactor: tm.Redactor,
}

// One eligible row captured by an index walk. Strings are owned.
@(private)
Collected :: struct {
	key, title, body: string,
}

// Fallible byte budget for index bytes and per-row scratch.
Budget :: struct {
	used: int,
	max:  int,
	peak: int,
}

@(private)
charge :: proc(b: ^Budget, n: int) -> bool {
	if n < 0 || n > b.max - b.used {return false}
	b.used += n
	b.peak = max(b.peak, b.used)
	return true
}

@(private)
refund :: proc(b: ^Budget, n: int) {
	b.used = max(0, b.used - n)
}

@(private)
Run :: struct {
	host:     ^Host,
	req:      ^Request,
	budget:   Budget,
	pins:     [SOURCE_COUNT]Pinned,
	want:     [SOURCE_COUNT]bool,
	bstore:   ^board.Store,
	nstore:   ^kstore.Store,
	bstate:   wb.State,
	nstate:   kn.State,
	have_b:   bool,
	have_n:   bool,
	bdigest:  u64,
	bversion: u64,
	nversion: u64,
	auth:     Authority,
	have_auth: bool,
	index:    ^hako.Index,
	// Index walks keep the prepared rows instead of building a disposable index.
	collect:  bool,
	rows:     [dynamic]Collected,
}

@(private)
collected_release :: proc(c: ^Collected) {
	if len(c.key) > 0 {delete(c.key)}
	if len(c.title) > 0 {delete(c.title)}
	if len(c.body) > 0 {delete(c.body)}
	c^ = {}
}

@(private)
run_release :: proc(r: ^Run) {
	for &row in r.rows {collected_release(&row)}
	delete(r.rows)
	if r.index != nil {hako.close(r.index)}
	if r.have_auth {authority_release(&r.auth)}
	if r.have_b {wb.state_release(&r.bstate)}
	if r.have_n {kn.state_release(&r.nstate)}
	if r.bstore != nil {board.close(r.bstore)}
	if r.nstore != nil {kstore.close(r.nstore)}
	for i in 0 ..< SOURCE_COUNT {pinned_release(&r.pins[i])}
	r^ = {}
}

@(private)
cancelled :: proc(r: ^Run) -> bool {
	if r.host.cancel != nil && sync.atomic_load(r.host.cancel) {return true}
	return r.host.interrupted != nil && r.host.interrupted(r.host.data)
}

@(private)
notify :: proc(r: ^Run, p: Phase) {
	if r.host.phase != nil {r.host.phase(r.host.data, p)}
}

request_valid :: proc(req: ^Request) -> bool {
	if req.limit < MIN_LIMIT || req.limit > MAX_LIMIT {return false}
	if len(req.query) == 0 || len(req.query) > MAX_QUERY_BYTES {return false}
	if req.topicless && req.topic != nil {return false}
	for i in 0 ..< len(req.query) {
		if req.query[i] == 0 {return false}
	}
	if len(req.classes) > MAX_CLASSES {return false}
	return true
}

// Default CLI owner policy: every actual Task of the one bound topic and every
// comment on those tasks. Principal and epoch are fixed because the grant is a
// pure function of the committed snapshot the same call revalidates.
owner_authority :: proc(b: Board_Binding, state: ^wb.State, allocator: mem.Allocator) -> (a: Authority, f: Failure) {
	topic, tok := wb.topic_make(b.topic)
	if !tok {return {}, .Usage}
	if !wb.topic_registered(state, topic) {return {}, .Missing}
	a = Authority{allocator = allocator, active = true, principal = 1, epoch = 1, ops = {.List, .Read, .Read_Content}}
	a.board.allocator = allocator
	a.board.active = true
	a.board.principal = 1
	a.board.epoch = 1
	topics, e0 := make([]wb.Topic_ID, 1, allocator)
	if e0 != .None {return {}, .Allocation}
	topics[0] = topic
	a.board.topics = topics
	tasks := make([dynamic]wb.Task_ID, allocator)
	for &t in state.tasks {
		if t.topic == topic && t.kind == .Task {
			if _, e := append(&tasks, t.id); e != .None {
				delete(tasks)
				authority_release(&a)
				return {}, .Allocation
			}
		}
	}
	comments := make([dynamic]wb.Comment_ID, allocator)
	for &c in state.comments {
		at := wb.find_task(state, c.task)
		if at < 0 {continue}
		pt := &state.tasks[at]
		if pt.topic == topic && pt.kind == .Task {
			if _, e := append(&comments, c.id); e != .None {
				delete(tasks)
				delete(comments)
				authority_release(&a)
				return {}, .Allocation
			}
		}
	}
	a.board.tasks = tasks[:]
	a.board.comments = comments[:]
	if !rt.grant_valid(&a.board) {
		authority_release(&a)
		return {}, .Too_Large
	}
	return a, .None
}

@(private)
authority_for :: proc(r: ^Run, state: ^wb.State) -> (a: Authority, f: Failure) {
	if r.host.authority != nil {
		got, ok := r.host.authority(r.host.data, state, context.allocator)
		if !ok {return {}, .Source}
		a = got
	} else if b, bok := r.host.bindings.board.?; bok && state != nil {
		derived, vf := owner_authority(b, state, context.allocator)
		if vf != .None {return {}, vf}
		a = derived
	} else {
		a = Authority{allocator = context.allocator, active = true, principal = 1, epoch = 1, ops = {.List, .Read, .Read_Content}}
		a.board.allocator = context.allocator
		a.board.active = true
		a.board.principal = 1
		a.board.epoch = 1
	}
	if a.principal == 0 || a.epoch == max(u64) || !rt.grant_valid(&a.board) {
		authority_release(&a)
		return {}, .Source
	}
	if !a.active {
		authority_release(&a)
		return {}, .Denied
	}
	return a, .None
}

// Walk, lock and pin every requested source in board-then-notes order.
@(private)
open_sources :: proc(r: ^Run) -> Failure {
	for i in 0 ..< SOURCE_COUNT {r.pins[i] = pinned_none()}
	// Host bindings are authority and may exceed the request: a source the scope
	// does not need is never opened. A needed source must be bound.
	if _, ok := r.host.bindings.board.?; r.want[SOURCE_BOARD] && !ok {return .Usage}
	if _, ok := r.host.bindings.notes.?; r.want[SOURCE_NOTES] && !ok {return .Usage}
	if b, ok := r.host.bindings.board.?; ok && r.want[SOURCE_BOARD] {
		p, f := pin_source(b.dir, BOARD_IMAGE)
		if f != .None {return f}
		r.pins[SOURCE_BOARD] = p
	}
	if n, ok := r.host.bindings.notes.?; ok && r.want[SOURCE_NOTES] {
		// Two names for one directory are refused before the image is looked up.
		if r.pins[SOURCE_BOARD].used {
			nfd, wf := walk_dir(n.dir)
			if wf == .None {
				dir := fd_ident(nfd)
				posix.close(posix.FD(nfd))
				if dir.ok && dir.dev == r.pins[SOURCE_BOARD].dir_dev && dir.ino == r.pins[SOURCE_BOARD].dir_ino {return .Inaccessible}
			}
		}
		p, f := pin_source(n.dir, NOTES_IMAGE)
		if f != .None {return f}
		r.pins[SOURCE_NOTES] = p
	}
	// Two names for one directory would double the evidence of one source.
	pb, pn := &r.pins[SOURCE_BOARD], &r.pins[SOURCE_NOTES]
	if pb.used && pn.used && pb.dir_dev == pn.dir_dev && pb.dir_ino == pn.dir_ino {
		return .Inaccessible
	}
	if pb.used {
		s, f := open_board_store(pb)
		if f != .None {return f}
		r.bstore = s
	}
	if pn.used {
		s, f := open_notes_store(pn)
		if f != .None {return f}
		r.nstore = s
	}
	return .None
}

@(private)
load_snapshots :: proc(r: ^Run) -> Failure {
	if r.bstore != nil {
		st, why := board.snapshot(r.bstore)
		if why != .None {return board_failure(why)}
		if st.version == max(u64) {
			wb.state_release(&st)
			return .Too_Large
		}
		r.bstate, r.have_b = st, true
		r.bversion = st.version
		r.bdigest = wb.state_digest(&r.bstate)
	}
	if r.nstore != nil {
		st, why := kstore.snapshot(r.nstore)
		if why != .None {return notes_failure(why)}
		if st.version == max(u64) {
			kn.state_release(&st)
			return .Too_Large
		}
		r.nstate, r.have_n = st, true
		r.nversion = st.version
	}
	return .None
}

@(private)
topic_filter_of :: proc(req: ^Request) -> Topic_Filter {
	f := Topic_Filter{unfiltered = !req.topicless && req.topic == nil, topicless = req.topicless}
	if t, ok := req.topic.?; ok {f.name = t}
	return f
}

@(private)
class_name :: proc(c: kn.Tag_Class) -> string {
	switch c {
	case .Topic: return "topic"
	case .Category: return "category"
	case .Decision: return "decision"
	case .Person: return "person"
	case .Event: return "event"
	case .Custom: return "custom"
	}
	return ""
}

@(private)
class_matches :: proc(tags: []kn.Tag, classes: []string) -> bool {
	if len(classes) == 0 {return true}
	for t in tags {
		for want in classes {
			if t.class == .Custom {
				if t.custom == want || want == "custom" {return true}
			} else if class_name(t.class) == want {
				return true
			}
		}
	}
	return false
}

@(private)
engine_failure :: proc "contextless" (e: hako.Error) -> Failure {
	#partial switch e {
	case .None: return .None
	case .Allocation: return .Allocation
	case .Invalid: return .Query
	}
	return .Engine
}

// Prepared (redacted, validated) board text, caller frees.
@(private)
prepare_text :: proc(text: string, allocator: mem.Allocator) -> (string, Failure) {
	out, why := kn.markdown_prepare(text, allocator)
	if why == .Out_Of_Memory {return "", .Allocation}
	if why != .None {return "", .Source}
	return out, .None
}

// Field as stored in the index: literal encoding or the raw text.
@(private)
field_for :: proc(r: ^Run, text: string, allocator: mem.Allocator) -> (field: string, owned: bool, f: Failure) {
	if r.req.mode == .Word {return text, false, .None}
	// Seven bytes per scalar: refuse before allocating when the budget cannot hold it.
	if len(text) > (r.budget.max - r.budget.used) / rt.CODE_BYTES {return "", false, .Too_Large}
	enc, ok := rt.encode_literal_limit(text, kn.MAX_MARKDOWN, allocator)
	if !ok {return "", false, .Too_Large}
	return enc, len(enc) > 0, .None
}

@(private)
clone_text :: proc(s: string) -> (string, bool) {
	if len(s) == 0 {return "", true}
	buf, err := make([]u8, len(s))
	if err != .None {return "", false}
	copy(buf, s)
	return string(buf), true
}

// Keep one prepared row for the index actions. Charges its bytes.
@(private)
collect_row :: proc(r: ^Run, kind: Key_Kind, id: u64, title, body: string) -> Failure {
	if !charge(&r.budget, len(title) + len(body) + KEY_MAX) {return .Too_Large}
	key := key_make(kind, id)
	row: Collected
	ok1, ok2, ok3: bool
	row.key, ok1 = clone_text(key_string(&key))
	row.title, ok2 = clone_text(title)
	row.body, ok3 = clone_text(body)
	if !(ok1 && ok2 && ok3) {
		collected_release(&row)
		return .Allocation
	}
	if _, err := append(&r.rows, row); err != .None {
		collected_release(&row)
		return .Allocation
	}
	return .None
}

// Upsert one row. Charges its fields to the budget for the life of the index.
@(private)
put_row :: proc(r: ^Run, kind: Key_Kind, id: u64, title, body: string) -> Failure {
	allocator := context.allocator
	if r.collect {return collect_row(r, kind, id, title, body)}
	tf, t_owned, f1 := field_for(r, title, allocator)
	if f1 != .None {return f1}
	defer if t_owned {delete(tf, allocator)}
	bf, b_owned, f2 := field_for(r, body, allocator)
	if f2 != .None {return f2}
	defer if b_owned {delete(bf, allocator)}
	if !charge(&r.budget, len(tf) + len(bf)) {return .Too_Large}
	key := key_make(kind, id)
	rec := hako.Record{key = {scope = HAKO_SCOPE, kind = .Document, id = key_string(&key)}, title = tf, body = bf}
	return engine_failure(hako.upsert(r.index, rec))
}

@(private)
build_board_rows :: proc(r: ^Run, include_comments, include_tasks: bool) -> Failure {
	b, bok := r.host.bindings.board.?
	if !bok || !r.have_b {return .None}
	if !filter_admits(topic_filter_of(r.req), b.topic, true) {return .None}
	view := rt.View{kinds = {.Task, .Comment}, mode = r.req.mode}
	g := &r.auth.board
	allocator := context.allocator
	if include_comments {
		// Comments first: their keys sort before items.
		for &c in r.bstate.comments {
			if cancelled(r) {return .Interrupted}
			at := wb.find_task(&r.bstate, c.task)
			if at < 0 {continue}
			if !rt.comment_readable(g, rt.task_readable(g, view, &r.bstate.tasks[at]), &c) {continue}
			body, pf := prepare_text(c.body, allocator)
			if pf != .None {return pf}
			f := put_row(r, .Comment, u64(c.id), "", body)
			if len(body) > 0 {delete(body, allocator)}
			if f != .None {return f}
		}
	}
	if include_tasks {
		for &t in r.bstate.tasks {
			if cancelled(r) {return .Interrupted}
			if !rt.task_indexed(g, view, &t) {continue}
			title, pf := prepare_text(t.title, allocator)
			if pf != .None {return pf}
			f := put_row(r, .Item, u64(t.id), title, "")
			if len(title) > 0 {delete(title, allocator)}
			if f != .None {return f}
		}
	}
	return .None
}

// Notes are listed over the snapshot to cursor exhaustion under the grant,
// then read with content permission and verified against their objects.
@(private)
note_grant :: proc(r: ^Run, scopes: []kn.Scope) -> kn.Grant {
	return kn.Grant{actor = .User, ops = r.auth.ops, scopes = scopes}
}

@(private)
build_note_rows :: proc(r: ^Run) -> Failure {
	n, nok := r.host.bindings.notes.?
	if !nok || !r.have_n {return .None}
	if !filter_admits(topic_filter_of(r.req), n.topic, false) {return .None}
	scopes := [1]kn.Scope{{library = n.library, notebook = n.notebook, topic = n.topic}}
	grant := note_grant(r, scopes[:])
	if .Read_Content not_in grant.ops || .List not_in grant.ops {return .None}
	filter := kn.Filter{library = r.req.library, notebook = r.req.notebook, category = kn.Category.Knowledge, topic = {kind = .Any}}
	allocator := context.allocator
	after := kn.Note_ID(0)
	for {
		if cancelled(r) {return .Interrupted}
		page, why := kn.list(&r.nstate, grant, filter, after, kn.MAX_PAGE, allocator)
		if why != .None {return notes_failure(why)}
		next := page.next
		for &row in page.rows {
			if cancelled(r) {
				kn.page_release(&page, allocator)
				return .Interrupted
			}
			if !class_matches(row.tags, r.req.classes) {continue}
			f := put_note(r, grant, &row)
			if f != .None {
				kn.page_release(&page, allocator)
				return f
			}
		}
		kn.page_release(&page, allocator)
		if next == 0 {break}
		after = next
	}
	return .None
}

@(private)
put_note :: proc(r: ^Run, grant: kn.Grant, row: ^kn.Summary) -> Failure {
	allocator := context.allocator
	if why := kstore.verify(r.nstore, &r.nstate, row.id, allocator); why != .None {return notes_failure(why)}
	text, why := kn.read_markdown(&r.nstate, grant, row.id, row.revision, allocator)
	if why != .None {return notes_failure(why)}
	defer if len(text) > 0 {delete(text, allocator)}
	return put_row(r, .Note, u64(row.id), row.title, text)
}

// Build the one index: keys in binary order (comment, item, note).
@(private)
build_index :: proc(r: ^Run) -> Failure {
	made, herr := hako.open_memory()
	if herr != .None {return engine_failure(herr)}
	r.index = made
	return walk_rows(r)
}

// The one eligibility walk: every row the scope, filters and grant admit is
// handed to put_row, which either indexes it or collects it for the index actions.
@(private)
walk_rows :: proc(r: ^Run) -> Failure {
	scope := r.req.scope
	if scope_needs_board(scope) {
		if f := build_board_rows(r, scope == .All || scope == .Work || scope == .Comments, scope == .All || scope == .Work || scope == .Tasks); f != .None {return f}
	}
	if scope_needs_notes(scope) {
		if f := build_note_rows(r); f != .None {return f}
	}
	return .None
}

// Hydrate the ranked hits from the captured snapshots: bounded title and
// snippet, one-based ranks, distinct keys. Output is frozen and caller-owned.
@(private)
hydrate :: proc(r: ^Run, hits: []hako.Hit, allocator: mem.Allocator) -> (res: Results, f: Failure) {
	rows, err := make([]Row, len(hits), allocator)
	if err != .None {return {}, .Allocation}
	res = Results{allocator = allocator, rows = rows}
	for h, i in hits {
		row, hf := hydrate_hit(r, h, i, allocator)
		if hf != .None {
			results_release(&res)
			return {}, hf
		}
		res.rows[i] = row
	}
	if !ranks_valid(res.rows) {
		results_release(&res)
		return {}, .Engine
	}
	return res, .None
}

// One ranked hit: temporary sources are released here, and on failure every
// row allocation made so far is freed so the caller only releases earlier rows.
@(private)
hydrate_hit :: proc(r: ^Run, h: hako.Hit, position: int, allocator: mem.Allocator) -> (row: Row, f: Failure) {
	if cancelled(r) {return {}, .Interrupted}
	kind, id, kok := key_parse(h.record.key.id)
	if !kok {return {}, .Engine}
	temp := context.allocator
	title_src, snip_src: string
	owned_a, owned_b := false, false
	defer {
		if owned_a && len(title_src) > 0 {delete(title_src, temp)}
		if owned_b && len(snip_src) > 0 {delete(snip_src, temp)}
	}
	note_summary: kn.Summary
	have_summary := false
	defer if have_summary {kn.summary_release(&note_summary, temp)}
	switch kind {
	case .Item:
		at := wb.find_task(&r.bstate, wb.Task_ID(id))
		if at < 0 {return {}, .Stale}
		p, pf := prepare_text(r.bstate.tasks[at].title, temp)
		if pf != .None {return {}, pf}
		title_src, snip_src = p, p
		owned_a = true
	case .Comment:
		ci := wb.find_comment(&r.bstate, wb.Comment_ID(id))
		if ci < 0 {return {}, .Stale}
		ti := wb.find_task(&r.bstate, r.bstate.comments[ci].task)
		if ti < 0 {return {}, .Stale}
		tp, pf := prepare_text(r.bstate.tasks[ti].title, temp)
		if pf != .None {return {}, pf}
		title_src, owned_a = tp, true
		bp, pf2 := prepare_text(r.bstate.comments[ci].body, temp)
		if pf2 != .None {return {}, pf2}
		snip_src, owned_b = bp, true
	case .Note:
		n, _ := r.host.bindings.notes.?
		scopes := [1]kn.Scope{{library = n.library, notebook = n.notebook, topic = n.topic}}
		grant := note_grant(r, scopes[:])
		sm, why := kn.detail(&r.nstate, grant, kn.Note_ID(id), temp)
		if why != .None {return {}, notes_failure(why)}
		note_summary, have_summary = sm, true
		title_src = note_summary.title
		md, mwhy := kn.read_markdown(&r.nstate, grant, kn.Note_ID(id), note_summary.revision, temp)
		if mwhy != .None {return {}, notes_failure(mwhy)}
		snip_src, owned_b = md, true
	}
	matched := snip_src
	if kind == .Note && h.field == .Title {matched = title_src}
	if kind == .Item {matched = title_src}
	doc, derr := make([]u8, len(h.record.key.id), allocator)
	if derr != .None {return {}, .Allocation}
	copy(doc, h.record.key.id)
	row = Row{doc_key = string(doc), rank = rank_of(position)}
	title, tok := rt.bounded_prefix(title_src, SNIPPET_SCALARS, allocator)
	if !tok {
		delete(row.doc_key, allocator)
		return {}, .Allocation
	}
	row.title = title
	snippet, sok := rt.hit_snippet(h, matched, r.req.mode, allocator)
	if !sok {
		delete(row.doc_key, allocator)
		delete(row.title, allocator)
		return {}, .Allocation
	}
	row.snippet = snippet
	return row, .None
}

// The final recheck under the held locks: same paths and directories, same
// committed files, same versions and digests, same authority.
@(private)
recheck :: proc(r: ^Run) -> Failure {
	checks: [SOURCE_COUNT]Check
	fresh_auth: Authority
	have_fresh := false
	defer if have_fresh {authority_release(&fresh_auth)}
	fresh_b: wb.State
	have_fresh_b := false
	defer if have_fresh_b {wb.state_release(&fresh_b)}
	if r.want[SOURCE_BOARD] {
		c := &checks[SOURCE_BOARD]
		b, _ := r.host.bindings.board.?
		c.path_same, c.image_same = pinned_unchanged(&r.pins[SOURCE_BOARD],b.dir, BOARD_IMAGE)
		st, why := board.snapshot(r.bstore)
		c.complete = why == .None
		if c.complete {
			fresh_b, have_fresh_b = st, true
			c.version_same = st.version == r.bversion && wb.state_digest(&fresh_b) == r.bdigest
		}
	}
	if r.want[SOURCE_NOTES] {
		c := &checks[SOURCE_NOTES]
		n, _ := r.host.bindings.notes.?
		c.path_same, c.image_same = pinned_unchanged(&r.pins[SOURCE_NOTES],n.dir, NOTES_IMAGE)
		st, why := kstore.snapshot(r.nstore)
		c.complete = why == .None
		if c.complete {
			c.version_same = st.version == r.nversion && len(st.notes) == len(r.nstate.notes) && len(st.changes) == len(r.nstate.changes)
			kn.state_release(&st)
		}
	}
	// The authority is read again from the fresh view and compared exactly.
	state: ^wb.State
	if have_fresh_b {
		state = &fresh_b
	} else if r.have_b {
		state = &r.bstate
	}
	a, af := authority_for(r, state)
	active := af != .Denied
	complete_auth := af == .None || af == .Denied
	if complete_auth && af == .None {
		fresh_auth, have_fresh = a, true
	}
	for i in 0 ..< SOURCE_COUNT {
		if !r.want[i] {continue}
		checks[i].active = active
		if !complete_auth {checks[i].complete = false}
		checks[i].grant_same = have_fresh && authority_equal(&r.auth, &fresh_auth) && fresh_auth.epoch >= r.auth.epoch
	}
	return publish_verdict(r.want, checks, cancelled(r))
}

// Execute one search. The host's bindings name the stores; req only narrows.
// On success the rows are frozen, owned by allocator and valid after return.
execute :: proc(host: ^Host, req: Request, allocator := context.allocator) -> (res: Results, f: Failure) {
	context.allocator = allocator
	rq := req
	if !request_valid(&rq) {return {}, .Usage}
	rn := Run{host = host, req = &rq}
	defer run_release(&rn)
	rn.budget.max = host.quota if host.quota > 0 else DEFAULT_QUOTA
	rn.want = {scope_needs_board(rq.scope), scope_needs_notes(rq.scope)}
	if cancelled(&rn) {return {}, .Interrupted}

	if f = open_sources(&rn); f != .None {return {}, f}
	notify(&rn, .Locked)
	if cancelled(&rn) {return {}, .Interrupted}
	if f = load_snapshots(&rn); f != .None {return {}, f}
	auth, af := authority_for(&rn, rn.have_b ? &rn.bstate : nil)
	if af != .None {return {}, af}
	rn.auth, rn.have_auth = auth, true
	notify(&rn, .Captured)

	if f = build_index(&rn); f != .None {return {}, f}
	notify(&rn, .Built)
	if cancelled(&rn) {return {}, .Interrupted}

	query_text := rq.query
	encoded: string
	if rq.mode == .Literal {
		enc, ok := rt.encode_literal(rq.query, allocator)
		if !ok {return {}, .Too_Large}
		encoded, query_text = enc, enc
	}
	defer if rq.mode == .Literal && len(encoded) > 0 {delete(encoded, allocator)}
	hits, herr := hako.query(rn.index, hako.Query{scope = HAKO_SCOPE, kind = .Document, text = query_text, relaxed = false, limit = rq.limit})
	if herr != .None {return {}, engine_failure(herr)}
	defer hako.free_hits(hits)
	if cancelled(&rn) {return {}, .Interrupted}

	staged, hf := hydrate(&rn, hits, allocator)
	if hf != .None {return {}, hf}
	notify(&rn, .Before_Publish)
	if v := recheck(&rn); v != .None {
		results_release(&staged)
		return {}, v
	}
	return staged, .None
}
