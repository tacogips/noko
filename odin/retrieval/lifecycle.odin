package retrieval

// The pure publication and return decisions. Session calls exactly these
// procedures, odin/retrieval/replay drives them from Quint traces and
// proofs/Retrieval.lean states the same rules. Nothing here touches Hako,
// the store or the allocator beyond cloning a watermark.

import "core:mem"
import wb "../workboard"

// Everything a view is valid for. Equality is lossless: the authority
// incarnation, the u64 board version, the principal, the grant epoch, the
// exact permissions and the view selector.
Generation :: struct {
	incarnation: u64,
	version:     u64,
	grant:       Grant, // owned
	view:        View,
}

generation_release :: proc(g: ^Generation) {
	grant_release(&g.grant)
	g^ = {}
}

view_equal :: proc(a, b: View) -> bool {
	if a.kinds != b.kinds || a.mode != b.mode {return false}
	at, aok := a.topic.?
	bt, bok := b.topic.?
	if aok != bok {return false}
	return !aok || at == bt
}

generation_equal :: proc(a, b: ^Generation) -> bool {
	when MUTANT == "skip_grant" {
		// Seeded defect: a generation that ignores the grant.
		return a.incarnation == b.incarnation && a.version == b.version && view_equal(a.view, b.view)
	} else {
		if a.incarnation != b.incarnation || a.version != b.version {return false}
		return grant_equal(&a.grant, &b.grant) && view_equal(a.view, b.view)
	}
}

// One session's attempt counter and watermark. The watermark is present only
// after a successful publish and changes only together with the live handle.
Machine :: struct {
	attempt:     u64,
	interrupted: bool,
	published:   bool,
	mark:        Generation, // owned while published
}

machine_release :: proc(m: ^Machine) {
	if m.published {generation_release(&m.mark)}
	m^ = {}
}

// Start an attempt. A newer attempt supersedes every earlier one. Counter
// wrap is refused, never reused.
machine_begin :: proc(m: ^Machine) -> (attempt: u64, ok: bool) {
	if m.attempt == max(u64) {return 0, false}
	m.attempt += 1
	m.interrupted = false
	return m.attempt, true
}

machine_interrupt :: proc(m: ^Machine) {
	m.interrupted = true
}

// Every capture, for a build, a publication or a return, first requires an
// active principal. A revoked grant is Denied before any generation compare.
capture_verdict :: proc(g: ^Grant) -> Failure {
	return .None if g.active else .Denied
}

// Decide whether a completed build may replace the live view. fresh is read
// under the guard immediately before this call. Only the current,
// uninterrupted, complete attempt whose fresh generation equals the built one
// may publish.
publish_verdict :: proc(m: ^Machine, attempt: u64, complete: bool, built, fresh: ^Generation, cancelled: bool) -> Failure {
	when MUTANT == "publish_interrupted" {
		// Seeded defect: interruption does not block publication.
	} else {
		if m.interrupted || cancelled {return .Interrupted}
		if !complete {return .Interrupted}
	}
	if attempt != m.attempt {return .Stale}
	if !generation_equal(built, fresh) {return .Stale}
	return .None
}

// Install the watermark. The caller swaps the handle in the same step. The
// new generation is moved in; the old watermark is released.
machine_commit :: proc(m: ^Machine, built: ^Generation) {
	if m.published {generation_release(&m.mark)}
	m.mark = built^
	built^ = {}
	m.published = true
}

// Decide whether results prepared from a fresh generation may be returned.
return_verdict :: proc(m: ^Machine, fresh: ^Generation) -> Failure {
	if !m.published {return .Unavailable}
	if !view_equal(m.mark.view, fresh.view) {return .Unavailable}
	if !generation_equal(&m.mark, fresh) {return .Stale}
	return .None
}

// --- eligibility -----------------------------------------------------------

topic_granted :: proc(g: ^Grant, t: wb.Topic_ID) -> bool {
	for x in g.topics {
		if x == t {return true}
	}
	return false
}

id_listed_task :: proc(ids: []wb.Task_ID, id: wb.Task_ID) -> bool {
	lo, hi := 0, len(ids)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ids[mid] < id {lo = mid + 1} else {hi = mid}
	}
	return lo < len(ids) && ids[lo] == id
}

id_listed_comment :: proc(ids: []wb.Comment_ID, id: wb.Comment_ID) -> bool {
	lo, hi := 0, len(ids)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ids[mid] < id {lo = mid + 1} else {hi = mid}
	}
	return lo < len(ids) && ids[lo] == id
}

// Scope (granted topic), selected topic and affirmative read access. Only
// Kind.Task items are searchable work.
task_readable :: proc(g: ^Grant, view: View, t: ^wb.Task) -> bool {
	if !g.active || t.kind != .Task {return false}
	if sel, ok := view.topic.?; ok && sel != t.topic {return false}
	if !topic_granted(g, t.topic) {return false}
	when MUTANT == "skip_read" {
		return true // seeded defect: topic grant alone is enough
	} else {
		return id_listed_task(g.tasks, t.id)
	}
}

comment_readable :: proc(g: ^Grant, parent_readable: bool, c: ^wb.Comment) -> bool {
	return parent_readable && id_listed_comment(g.comments, c.id)
}

// Eligible index rows by source kind: the tasks and comments a view contains.
task_indexed :: proc(g: ^Grant, view: View, t: ^wb.Task) -> bool {
	return .Task in view.kinds && task_readable(g, view, t)
}

// Visible identifiers for a state, in index order (tasks then comments, each
// ascending). Used by the replay and the differential reference.
visible_ids :: proc(g: ^Grant, view: View, s: ^wb.State, allocator: mem.Allocator) -> (tasks: [dynamic]wb.Task_ID, comments: [dynamic]wb.Comment_ID, ok: bool) {
	tasks = make([dynamic]wb.Task_ID, allocator)
	comments = make([dynamic]wb.Comment_ID, allocator)
	for &t in s.tasks {
		if task_indexed(g, view, &t) {
			if _, err := append(&tasks, t.id); err != .None {return tasks, comments, false}
		}
	}
	if .Comment in view.kinds {
		for &c in s.comments {
			at := wb.find_task(s, c.task)
			if at < 0 {continue}
			if comment_readable(g, task_readable(g, view, &s.tasks[at]), &c) {
				if _, err := append(&comments, c.id); err != .None {return tasks, comments, false}
			}
		}
	}
	return tasks, comments, true
}
