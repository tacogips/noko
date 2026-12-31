#+build darwin
// The reader behind the screen. It runs on the worker thread only.
//
// Each of the three parts keeps the rows of its last good read. A part is read
// again when the stamp of its files changed, on a full read, or a few reads
// after a failure, so an idle screen costs a few lstat calls (invariants I1,
// I2). Rows of one read live in one Bundle, which replaces the old one only
// when it is complete (I7).
package flows_screen

import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

import appmodel "../../appmodel"
import appservice "../../appservice"
import ph "../../planhost"
import pkgcli "../../pkgcli"
import flowcanvas "canvas"

// Heap allocated: its arena must not move. Each kind of read uses its own field.
@(private)
Bundle :: struct {
	arena:       virtual.Arena,
	workflows:   []Workflow,
	listed:      []Listed, // one listing, sorted by name
	cut_off:     bool, // the listing misses hits
	search_fits: bool, // confirmed offered response fits the independent reread
	packages:    []Package, // the merge
	more:        bool,
	graph:       Graph,
}

@(private)
Part_State :: struct {
	bundle:    ^Bundle, // the last good read; nil before one
	stamp:     Stamp, // taken before that read or failure
	seen:      Stamp, // taken in the present call
	stale:     bool,
	ready:     bool,
	retry_in:  int, // reads until a failed part is read again; 0 none
	problem:   [MAX_PROBLEM_TEXT]u8,
	problem_n: int,
}

// An offer identity is a row key, at most MAX_KEYS, above a serial of 32 bits,
// so it stays below appshell.MAX_TARGET_KEY.
@(private)
OFFER_SERIALS :: u64(1) << 32 - 1

@(private)
CHANGED_UNDER :: "The workflow changed while it was read. Noko reads it again."

Reader :: struct {
	store:       Store,
	allocator:   mem.Allocator,
	scratch:     virtual.Arena, // reset at the start of each call
	keys:        map[string]u64, // owns its keys, "w:" or "p:" in front
	next_key:    u64,
	offer_serial: u64, // of the last offer identity, at most OFFER_SERIALS
	parts:       [Part]Part_State,
	merged:      ^Bundle, // packages of both listings
	graph:       ^Bundle,
	wanted:      u64, // the workflow to draw; 0 none
	desktop_inputs: ^ph.Input_Set, // lifetime: Source owns while desktop_target is set
	desktop_target, desktop_sequence: u64,
	wanted_at:   int, // its row in the workflow bundle
	visits:      int, // workflow rows looked at, counted in tests
	graph_stale: bool,
	graph_retry: int, // reads until a refused or mismatched graph is read again
	graph_starved: bool, // no memory for the graph of wanted
	serial:      u64,
	result_key:  u64,
	result_code: Act_Code,
	result_text: [MAX_RESULT_TEXT]u8,
	result_n:    int,
	result_warning_at: int,
	relist:      bit_set[Part], // listings not tried since the last install
	dirty:       bool, // something changed since the last publication
}

reader_open :: proc(store: Store, a: mem.Allocator) -> (^Reader, bool) {
	r, err := new(Reader, a)
	if err != nil {return nil, false}
	r.store, r.allocator = store, a
	r.keys = make(map[string]u64, a)
	if virtual.arena_init_growing(&r.scratch) != nil {
		reader_close(r)
		return nil, false
	}
	for &p in r.parts {p.stale = true}
	return r, true
}

reader_close :: proc(r: ^Reader) {
	if r == nil {return}
	for &p in r.parts {bundle_free(r, p.bundle)}
	bundle_free(r, r.merged)
	bundle_free(r, r.graph)
	for key in r.keys {delete(key, r.allocator)}
	delete(r.keys)
	virtual.arena_destroy(&r.scratch)
	free(r, r.allocator)
}

@(private)
bundle_new :: proc(r: ^Reader) -> (^Bundle, bool) {
	b, err := new(Bundle, r.allocator)
	if err != nil {return nil, false}
	if virtual.arena_init_growing(&b.arena) != nil {
		free(b, r.allocator)
		return nil, false
	}
	return b, true
}

@(private)
bundle_free :: proc(r: ^Reader, b: ^Bundle) {
	if b == nil {return}
	virtual.arena_destroy(&b.arena)
	free(b, r.allocator)
}

// The key of a name, which never names another one while the reader lives (I6).
// 0: no memory or too many names; the row is shown and cannot be selected.
@(private)
key_of :: proc(r: ^Reader, kind: u8, name: string) -> u64 {
	buf: [640]u8
	if len(name) + 2 > len(buf) {return 0}
	buf[0], buf[1] = kind, ':'
	copy(buf[2:], name)
	text := string(buf[:len(name) + 2])
	if key, has := r.keys[text]; has {return key}
	if len(r.keys) >= MAX_KEYS {return 0}
	owned, err := strings.clone(text, r.allocator)
	if err != nil {return 0}
	if reserve(&r.keys, len(r.keys) + 1) != nil {
		delete(owned, r.allocator)
		return 0
	}
	r.keys[owned] = r.next_key + 1
	// A map insertion without memory is silent.
	if _, stored := r.keys[owned]; !stored {
		delete(owned, r.allocator)
		return 0
	}
	r.next_key += 1
	return r.next_key
}

@(private)
problem_of :: proc(p: ^Part_State) -> string {
	return string(p.problem[:p.problem_n])
}

// True when the text shown changed.
@(private)
part_failed :: proc(p: ^Part_State, text: string) -> bool {
	p.retry_in = RETRY_READS
	shown := cut(text, MAX_PROBLEM_TEXT)
	if problem_of(p) == shown {return false}
	p.problem_n = copy(p.problem[:], shown)
	return true
}

// Replaces the bundle of a part and clears its problem. True when what is shown
// changed: rows, the first read or the problem.
@(private)
part_succeeded :: proc(p: ^Part_State, same_rows: bool) -> bool {
	changed := !same_rows || !p.ready || p.problem_n != 0
	p.ready, p.problem_n, p.retry_in = true, 0, 0
	return changed
}

// The end of a list read whose rows are good: failed is what the switch of the
// drawn workflow said, "" for nothing. A failure that repeats is no change.
@(private)
part_read :: proc(p: ^Part_State, same_rows: bool, failed: string) -> bool {
	if failed == "" {return part_succeeded(p, same_rows)}
	changed := !same_rows || !p.ready
	p.ready = true
	return part_failed(p, failed) || changed
}

@(private)
touch_row :: proc(r: ^Reader) {
	when ODIN_TEST {r.visits += 1}
}

// The row of a workflow, -1 none. A search: for a click and for new rows only.
@(private)
index_of :: proc(r: ^Reader, key: u64) -> int {
	b := r.parts[.Workflows].bundle
	if b == nil || key == 0 {return -1}
	for row, i in b.workflows {
		touch_row(r)
		if row.key == key {return i}
	}
	return -1
}

// The row of the wanted workflow, without a search. Borrowed until the workflow
// bundle is replaced.
@(private)
wanted_row :: proc(r: ^Reader) -> ^Workflow {
	b := r.parts[.Workflows].bundle
	if b == nil || r.wanted == 0 || r.wanted_at < 0 || r.wanted_at >= len(b.workflows) {return nil}
	touch_row(r)
	row := &b.workflows[r.wanted_at]
	return row if row.key == r.wanted else nil
}

@(private)
found_by_id :: proc(a, b: Found) -> bool {
	return a.id < b.id
}

@(private)
same_workflows :: proc(a, b: []Workflow) -> bool {
	if len(a) != len(b) {return false}
	for row, i in a {
		if row.key != b[i].key || row.id != b[i].id || row.sequence != b[i].sequence {return false}
	}
	return true
}

@(private)
read_workflows :: proc(r: ^Reader) -> bool {
	p := &r.parts[.Workflows]
	scratch := virtual.arena_allocator(&r.scratch)
	found, problem := r.store.workflows(r.store.user, scratch)
	if problem != "" {return part_failed(p, problem)}
	b, ok := bundle_new(r)
	if !ok {return part_failed(p, NO_MEMORY)}
	a := virtual.arena_allocator(&b.arena)
	slice.sort_by(found, found_by_id)
	count := min(len(found), MAX_WORKFLOWS)
	rows, err := make([]Workflow, count, a)
	if err != nil {
		bundle_free(r, b)
		return part_failed(p, NO_MEMORY)
	}
	for f, i in found[:count] {
		id, cerr := strings.clone(f.id, a)
		if cerr != nil {
			bundle_free(r, b)
			return part_failed(p, NO_MEMORY)
		}
		rows[i] = {key = key_of(r, 'w', id), id = id, sequence = f.sequence}
	}
	b.workflows = rows
	same := p.bundle != nil && same_workflows(p.bundle.workflows, rows)
	removed := false
	if same {
		bundle_free(r, b)
	} else {
		bundle_free(r, p.bundle)
		p.bundle = b
		if r.wanted != 0 {
			r.wanted_at = index_of(r, r.wanted)
			// A wanted workflow that left the list takes its graph along.
			if r.wanted_at < 0 {
				r.wanted, r.graph_starved = 0, false
				bundle_free(r, r.graph)
				r.graph = nil
				removed = true
			}
		}
	}
	// The catalog changed, and a switch changes no version.
	switched, failed := refresh_active(r)
	return part_read(p, same, failed) || switched || removed
}

// The list rows do not say whether a workflow is on, so it is asked for the
// drawn graph alone, and only after the list was read again (I1). The bit moves
// no step: nothing is read or laid out anew. changed is true when the graph
// shows something else; failed is the problem of the list, to be tried again.
@(private)
refresh_active :: proc(r: ^Reader) -> (changed: bool, failed: string) {
	if r.wanted == 0 || r.graph == nil || r.graph_stale {return}
	g := &r.graph.graph
	row := wanted_row(r)
	if row == nil || g.key != r.wanted || g.problem != "" || g.row_sequence != row.sequence {return}
	now, problem := r.store.activation(r.store.user, row.id, virtual.arena_allocator(&r.scratch))
	if problem != "" {return false, problem}
	if !now.known {return}
	if now.sequence != g.row_sequence {
		// The switch of another version says nothing about these steps. The
		// list and the graph are read again after a wait.
		changed = !g.unsure
		g.unsure = true
		r.graph_stale, r.graph_retry = true, RETRY_READS
		return changed, CHANGED_UNDER
	}
	if now.active == g.active {return}
	g.active = now.active
	return true, ""
}

@(private)
listed_of :: proc(p: ^Part_State) -> []Listed {
	return p.bundle.listed if p.bundle != nil else nil
}

@(private)
same_listed :: proc(a, b: []Listed) -> bool {
	if len(a) != len(b) {return false}
	for row, i in a {
		if row != b[i] {return false}
	}
	return true
}

// The identity of what row offers: the one of the row before while version,
// kind, directory, registry, root and the displayed texts are the same, else a
// new one. 0 when nothing can be installed or
// the serials are used up.
@(private)
offer_of :: proc(r: ^Reader, row: ^Package, before: ^Package, search_fits: bool) -> u64 {
	if !search_fits || row.key == 0 || row.state != .Offered {return 0}
	same_source := before != nil && before.registry == row.registry && before.root == row.root
	when MUTANT == "source_blind" {
		same_source = true
	}
	same_texts := before != nil && before.title == row.title && before.description == row.description &&
		before.workflows == row.workflows && before.tags == row.tags
	if before != nil && before.offer != 0 && before.key == row.key && before.offered == row.offered &&
	   before.kind == row.kind && before.directory == row.directory && same_source && same_texts {
		return before.offer
	}
	if r.offer_serial >= OFFER_SERIALS {return 0}
	r.offer_serial += 1
	return row.key << 32 | r.offer_serial
}

// Keys and offer identities of a new merge. Both merges are sorted by name.
@(private)
identify :: proc(r: ^Reader, rows: []Package, search_fits: bool) {
	old: []Package
	if r.merged != nil {old = r.merged.packages}
	j := 0
	for &row in rows {
		row.key = key_of(r, 'p', row.name)
		for j < len(old) && old[j].name < row.name {j += 1}
		row.offer = offer_of(r, &row, &old[j] if j < len(old) && old[j].name == row.name else nil, search_fits)
	}
}

// Rows that got no key without memory get one now. True when one did.
@(private)
key_missing :: proc(r: ^Reader) -> (keyed: bool) {
	if r.merged == nil {return false}
	for &row in r.merged.packages {
		if row.key != 0 {continue}
		row.key = key_of(r, 'p', row.name)
		row.offer = offer_of(r, &row, nil, r.merged.search_fits)
		if row.key != 0 {keyed = true}
	}
	return
}

@(private)
read_listing :: proc(r: ^Reader, part: Part) -> bool {
	p := &r.parts[part]
	scratch := virtual.arena_allocator(&r.scratch)
	text, problem: string
	// The offered rows with their sources, from one reading. lifetime: of
	// r.allocator, released here; the bundle holds copies.
	found: []pkgcli.Listed_Offer
	defer pkgcli.listing_destroy(found, r.allocator)
	if part == .Offered {
		found, problem = r.store.offered(r.store.user, r.allocator)
	} else {
		text, problem = r.store.packages(r.store.user, .Installed, scratch)
	}
	if problem != "" {return part_failed(p, problem)}
	b, ok := bundle_new(r)
	if !ok {return part_failed(p, NO_MEMORY)}
	a := virtual.arena_allocator(&b.arena)
	built: bool
	if part == .Offered {
		b.search_fits = search_response_fits(found)
		b.listed, b.cut_off, built = offered_listing(found, a)
	} else {
		b.listed, built = parse_listing(text, a, scratch)
	}
	if !built {
		bundle_free(r, b)
		return part_failed(p, NO_MEMORY if part == .Offered else CANNOT_READ_PACKAGES)
	}
	if p.bundle != nil && p.bundle.cut_off == b.cut_off &&
	   p.bundle.search_fits == b.search_fits && same_listed(p.bundle.listed, b.listed) {
		bundle_free(r, b)
		keyed := key_missing(r)
		return part_succeeded(p, true) || keyed
	}
	// Merge before the old rows are released, so that the two always agree.
	m, made := bundle_new(r)
	if !made {
		bundle_free(r, b)
		return part_failed(p, NO_MEMORY)
	}
	installed := b.listed if part == .Installed else listed_of(&r.parts[.Installed])
	offered := b.listed if part == .Offered else listed_of(&r.parts[.Offered])
	last_offered := b if part == .Offered else r.parts[.Offered].bundle
	merged: bool
	m.packages, m.more, merged = merge_listings(installed, offered, last_offered != nil && last_offered.cut_off, virtual.arena_allocator(&m.arena))
	if !merged {
		bundle_free(r, b)
		bundle_free(r, m)
		return part_failed(p, NO_MEMORY)
	}
	m.search_fits = last_offered != nil && last_offered.search_fits
	identify(r, m.packages, m.search_fits)
	bundle_free(r, p.bundle)
	p.bundle = b
	bundle_free(r, r.merged)
	r.merged = m
	_ = part_succeeded(p, false)
	return true
}

@(private)
graph_due :: proc(r: ^Reader) -> bool {
	if r.wanted == 0 || r.graph_retry > 0 {return false}
	row := wanted_row(r)
	if row == nil {return false}
	return r.graph_stale || r.graph == nil || r.graph.graph.key != r.wanted || row.sequence != r.graph.graph.row_sequence
}

@(private)
same_graph :: proc(a, b: ^Graph) -> bool {
	if a.key != b.key || a.row_sequence != b.row_sequence || a.sequence != b.sequence || a.active != b.active || a.unsure != b.unsure {return false}
	if a.problem != b.problem || a.entry != b.entry || a.world != b.world {return false}
	if len(a.steps) != len(b.steps) || len(a.edges) != len(b.edges) {return false}
	for s, i in a.steps {
		if s != b.steps[i] {return false}
	}
	for e, i in a.edges {
		if e != b.edges[i] {return false}
	}
	return true
}

// Reads the graph of the wanted workflow. True when what is shown changed.
@(private)
read_graph :: proc(r: ^Reader) -> bool {
	row := wanted_row(r)
	if row == nil {
		r.graph_stale = false
		return false
	}
	scratch := virtual.arena_allocator(&r.scratch)
	// row.id lives in the workflow bundle, which this call does not replace.
	def: Definition
	problem: string
	inputs: ph.Inputs
	if r.desktop_inputs != nil && r.desktop_target == row.key && r.desktop_sequence == u64(row.sequence) && r.store.definition_inputs != nil {
		inputs = ph.input_view(r.desktop_inputs)
		def, problem = r.store.definition_inputs(r.store.user, row.id, row.sequence, inputs, scratch)
	} else {
		def, problem = r.store.definition(r.store.user, row.id, scratch)
	}

	defer if r.desktop_inputs != nil && r.desktop_target == row.key &&
		r.desktop_sequence == u64(row.sequence) && r.store.definition_inputs != nil {mem.zero_slice(def.bytes)}
	// A catalog that refused to close is closed by the next call that opens it,
	// so a read is due even though this one is answered.
	held := r.store.held(r.store.user)
	b, ok := bundle_new(r)
	if !ok {
		// The request stays: it is due again when the wait is over.
		r.graph_stale, r.graph_retry = true, RETRY_READS
		first := !r.graph_starved
		r.graph_starved = true
		return first
	}
	changed := r.graph_starved
	r.graph_stale, r.graph_starved = false, false
	a := virtual.arena_allocator(&b.arena)
	g := &b.graph
	g.key, g.row_sequence = r.wanted, row.sequence
	if problem != "" {
		text, err := strings.clone(problem, a)
		g.problem = text if err == nil else NO_MEMORY
	} else if def.sequence != row.sequence {
		// The steps of another version are not the ones of this row. The list
		// and the graph are read again after a wait.
		g.problem = CHANGED_UNDER
		r.graph_stale, r.graph_retry = true, RETRY_READS
		r.parts[.Workflows].retry_in = RETRY_READS
	} else {
		g.sequence, g.active = def.sequence, def.active
		if !graph_build(g, def.bytes, a, scratch, inputs) {g.problem = STEPS_UNREADABLE}
	}
	if held {r.graph_stale, r.graph_retry = true, RETRY_READS}
	if r.graph != nil && same_graph(&r.graph.graph, g) {
		bundle_free(r, b)
		return changed
	}
	bundle_free(r, r.graph)
	r.graph = b
	return true
}

@(private)
publish :: proc(r: ^Reader, draft: ^appmodel.Draft) -> bool {
	data, ok := appmodel.draft_new(draft, Data)
	if !ok {return false}
	a := draft.allocator
	for part in Part {
		p := &r.parts[part]
		note := &data.notes[part]
		note.ready = p.ready
		if p.problem_n > 0 {
			note.problem = keep(problem_of(p), a) or_return
		}
	}
	if b := r.parts[.Workflows].bundle; b != nil {
		rows, err := make([]Workflow, len(b.workflows), a)
		if err != nil {return false}
		for row, i in b.workflows {
			rows[i] = row
			rows[i].id = keep(row.id, a) or_return
		}
		data.workflows = rows
	}
	if m := r.merged; m != nil {
		rows, err := make([]Package, len(m.packages), a)
		if err != nil {return false}
		for row, i in m.packages {
			out := row
			out.name = keep(row.name, a) or_return
			out.title = keep(row.title, a) or_return
			out.description = keep(row.description, a) or_return
			out.offered = keep(row.offered, a) or_return
			out.installed = keep(row.installed, a) or_return
			// The totals are counted here, so that no frame visits the rows.
			if row.installed != "" {data.installed += 1}
			if row.offers > 0 {data.offered += 1}
			out.directory = keep(row.directory, a) or_return
			out.kind = keep(row.kind, a) or_return
			out.workflows = keep(row.workflows, a) or_return
			out.needs = keep(row.needs, a) or_return
			out.tags = keep(row.tags, a) or_return
			out.registry = keep(row.registry, a) or_return
			out.root = keep(row.root, a) or_return
			rows[i] = out
		}
		data.packages, data.more_packages = rows, m.more
	}
	data.wanted = r.wanted
	data.starved = r.wanted if r.graph_starved else 0
	if r.wanted != 0 && r.graph != nil {
		g := r.graph.graph
		out := g
		out.problem = keep(g.problem, a) or_return
		steps, serr := make([]Step, len(g.steps), a)
		edges, eerr := make([]flowcanvas.Edge, len(g.edges), a)
		if serr != nil || eerr != nil {return false}
		for s, i in g.steps {
			steps[i] = s
			steps[i].name = keep(s.name, a) or_return
		}
		copy(edges, g.edges)
		out.steps, out.edges = steps, edges
		data.graph = out
	}
	data.result = {serial = r.serial, key = r.result_key, code = r.result_code, warning_at = r.result_warning_at, relisted = r.relist == {}}
	data.result.text = keep(string(r.result_text[:r.result_n]), a) or_return
	return true
}

reader_read :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	free_all(virtual.arena_allocator(&r.scratch))
	if full {
		for &p in r.parts {p.stale = true}
		r.graph_stale = true
		r.graph_retry = 0
	}
	if r.graph_retry > 0 {r.graph_retry -= 1}
	for part in Part {
		p := &r.parts[part]
		p.seen = r.store.stamp(r.store.user, part)
		if MUTANT == "reread" || p.seen != p.stamp {
			p.stale = true
		} else if p.retry_in > 0 {
			p.retry_in -= 1
			if p.retry_in == 0 {p.stale = true}
		}
	}
	// Workflows, graph, Installed, Offered: one change per call, so that the
	// other screens get their turn between slow listings.
	for item in 0 ..< 4 {
		if stop != nil && appservice.signal_stopped(stop) {return .Unchanged}
		changed := false
		switch item {
		case 1:
			if graph_due(r) {changed = read_graph(r)}
		case:
			part := Part.Workflows if item == 0 else (Part.Installed if item == 2 else Part.Offered)
			p := &r.parts[part]
			if p.stale {
				p.stale, p.stamp = false, p.seen
				p.retry_in = 0
				changed = read_workflows(r) if part == .Workflows else read_listing(r, part)
				// The second listing of an install is published even when no row
				// changed, so that the screen can see that both were tried.
				if part in r.relist {
					r.relist -= {part}
					changed = changed || r.relist == {}
				}
			}
		}
		if changed {
			r.dirty = true
			break
		}
	}
	if !r.dirty {return .Unchanged}
	if !publish(r, draft) {
		set_problem(problem, NO_MEMORY)
		return .Failed
	}
	r.dirty = false
	for &p in r.parts {
		if p.stale {return .More}
	}
	return .More if graph_due(r) else .Published
}

@(private)
package_of :: proc(r: ^Reader, key: u64) -> ^Package {
	if r.merged == nil || key == 0 {return nil}
	for &row in r.merged.packages {
		if row.key == key {return &row}
	}
	return nil
}

// Publishes the outcome of an install and has both listings read again.
@(private)
finish_install :: proc(r: ^Reader, key: u64, code: Act_Code, text: string, warning_at := 0) -> u8 {
	r.serial += 1
	r.result_warning_at = warning_at
	r.result_key, r.result_code = key, code
	r.result_n = copy(r.result_text[:], cut(text, MAX_RESULT_TEXT))
	r.relist = {.Installed, .Offered}
	for part in ([2]Part{.Installed, .Offered}) {
		r.parts[part].stale = true
		r.parts[part].retry_in = 0
	}
	r.dirty = true
	return u8(code)
}

@(private)
install :: proc(r: ^Reader, offer: u64) -> u8 {
	scratch := virtual.arena_allocator(&r.scratch)
	key := offer >> 32
	// The row lives in the merged bundle, which only a read replaces.
	row := package_of(r, key)
	if row == nil || row.state != .Offered {
		return finish_install(r, key, .Gone, "This package is not offered any more.")
	}
	CHANGED :: "The registry changed. Look at it again before you install."
	// Only a current offer from a confirmed response that fits can be clicked.
	if row.offer == 0 || !r.merged.search_fits || row.offer != offer {return finish_install(r, key, .Changed, CHANGED)}
	// Install only what was shown (I3). The name is checked against the registry
	// again, never taken as a path (I4).
	when MUTANT != "blind_install" {
		text, problem := r.store.packages(r.store.user, .Offered, scratch)
		if problem != "" {return finish_install(r, key, .Failed, problem)}
		same, read := still_offered(text, row.name, row.offered, row.directory, {row.title, row.description, row.workflows, row.tags}, scratch)
		if !read {return finish_install(r, key, .Failed, CANNOT_READ_PACKAGES)}
		if !same {return finish_install(r, key, .Changed, CHANGED)}
	}
	// The identity that was listed, never one looked up now.
	// lifetime: the row lives in the merged bundle, which only a read replaces.
	shown := pkgcli.Offer{row.registry, row.root, row.directory, row.kind, row.name, row.offered}
	report, warning, failure, unknown := r.store.install(r.store.user, shown, scratch)
	// Never asked again from here: the relists show what the store holds.
	if unknown {return finish_install(r, key, .Unknown, INSTALL_UNKNOWN)}
	if failure != "" {return finish_install(r, key, .Failed, failure)}
	out: [MAX_RESULT_TEXT]u8
	said, warning_at := install_text(out[:], row.name, row.offered, report, warning, scratch)
	return finish_install(r, key, .Done, said, warning_at)
}

reader_act :: proc(r: ^Reader, action: appmodel.Action) -> u8 {
	free_all(virtual.arena_allocator(&r.scratch))
	switch action.verb {
	case VERB_SHOW:
		at := index_of(r, action.key)
		if at < 0 {return u8(Act_Code.Gone)}
		if r.wanted != action.key {
			// Published even when the graph cannot be read yet, so that the screen
			// sees what the reader wants.
			r.wanted, r.graph_starved, r.dirty = action.key, false, true
		}
		r.wanted_at, r.graph_retry = at, 0
		// A click on a row that failed reads it again.
		if r.graph != nil && r.graph.graph.key == action.key && r.graph.graph.problem != "" {r.graph_stale = true}
		return u8(Act_Code.Done)
	case VERB_INSTALL:
		return install(r, action.key)
	}
	return appmodel.CODE_UNSUPPORTED
}
