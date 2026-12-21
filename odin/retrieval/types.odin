// Package retrieval is a disposable, in-memory search view over a committed
// workboard snapshot. The workboard store stays the only authority. Hako
// (vendor/hako/search) owns FTS5, matching and ranking. See contract.md.
package retrieval

import "core:mem"
import hako "../../vendor/hako/search"
import wb "../workboard"

// Test-only seeded defects for the negative controls. Empty in production.
MUTANT :: #config(RETRIEVAL_MUTANT, "")

MAX_QUERY_BYTES :: 4096
MIN_LIMIT :: 1
MAX_LIMIT :: 50
DISPLAY_SCALARS :: 200 // titles and snippets, 800 bytes at most
DISPLAY_BYTES :: DISPLAY_SCALARS * 4
// One scalar becomes a marker plus six hexadecimal digits in literal mode.
CODE_BYTES :: 7
MAX_FIELD_BYTES :: wb.MAX_TEXT * CODE_BYTES
HAKO_SCOPE :: "noko-retrieval"
ID_DIGITS :: 20

Failure :: enum u8 {
	None,
	Invalid, // malformed selector, text or limit
	Unavailable, // no published view for this selector, or session busy
	Denied, // the grant is inactive (revoked principal)
	Stale, // the published view no longer matches authority and grant
	Interrupted, // a build was cancelled or superseded
	Allocation,
	Source, // store, grant provider or counter failure
	Engine, // Hako failure
}

// Kinds of indexed source. A committed-note projection can later add a case
// here without changing the identity of tasks and comments.
Source_Kind :: enum u8 {
	Task,
	Comment,
}
Kinds :: bit_set[Source_Kind;u8]

Match_Mode :: enum u8 {
	Literal, // exact scalar containment, internal quotes and OR are data
	Word, // Hako word search with native substring fallback
}

// The selector that one published index answers. Search requires equality.
View :: struct {
	kinds: Kinds,
	topic: Maybe(wb.Topic_ID),
	mode:  Match_Mode,
}

// An immutable permission set supplied by the trusted host. Deny by default:
// only listed topics, tasks and comments can ever be indexed. All three lists
// are strictly ascending. epoch never repeats for a changed set; a revoke
// followed by a restore advances it.
Grant :: struct {
	allocator: mem.Allocator,
	active:    bool,
	principal: u64,
	epoch:     u64,
	topics:    []wb.Topic_ID,
	tasks:     []wb.Task_ID,
	comments:  []wb.Comment_ID,
}

// The host lends the source until close. enter and leave bracket one consistent
// read of the grant and of every board writer; they must exclude grant changes
// and apply for as long as they are held. interrupted is optional.
Source :: struct {
	data:        rawptr,
	read_grant:  proc(data: rawptr, allocator: mem.Allocator) -> (Grant, bool),
	enter:       proc(data: rawptr),
	leave:       proc(data: rawptr),
	interrupted: proc(data: rawptr) -> bool,
}

Hit :: struct {
	kind:    Source_Kind,
	task:    wb.Task_ID,
	comment: wb.Comment_ID, // zero for a task hit
	version: u64, // committed State.version of the snapshot that produced it
	rank:    int, // one-based
	stage:   hako.Stage,
	score:   f64,
	title:   string, // display title of the task, bounded
	snippet: string, // bounded window around the match
}

// Owned by the caller; release with the same allocator. Survives close.
Results :: struct {
	allocator: mem.Allocator,
	hits:      []Hit,
}

results_release :: proc(r: ^Results) {
	for h in r.hits {
		delete(h.title, r.allocator)
		delete(h.snippet, r.allocator)
	}
	delete(r.hits, r.allocator)
	r^ = {}
}

grant_release :: proc(g: ^Grant) {
	delete(g.topics, g.allocator)
	delete(g.tasks, g.allocator)
	delete(g.comments, g.allocator)
	g^ = {}
}

// Pure shape check: bounded, strictly ascending, canonical topics.
grant_valid :: proc(g: ^Grant) -> bool {
	if len(g.topics) > wb.MAX_ROWS || len(g.tasks) > wb.MAX_ROWS || len(g.comments) > wb.MAX_ROWS {return false}
	for t, i in g.topics {
		if !wb.topic_valid(t) {return false}
		for j in 0 ..< i {
			if g.topics[j] == t {return false}
		}
	}
	for t, i in g.tasks {
		if t == 0 || (i > 0 && g.tasks[i - 1] >= t) {return false}
	}
	for c, i in g.comments {
		if c == 0 || (i > 0 && g.comments[i - 1] >= c) {return false}
	}
	return true
}

// Deep copy so a generation owns its permissions exactly.
grant_clone :: proc(g: ^Grant, allocator: mem.Allocator) -> (out: Grant, ok: bool) {
	out = Grant{allocator = allocator, active = g.active, principal = g.principal, epoch = g.epoch}
	topics, e1 := make([]wb.Topic_ID, len(g.topics), allocator)
	if e1 != .None {return {}, false}
	tasks, e2 := make([]wb.Task_ID, len(g.tasks), allocator)
	if e2 != .None {
		delete(topics, allocator)
		return {}, false
	}
	comments, e3 := make([]wb.Comment_ID, len(g.comments), allocator)
	if e3 != .None {
		delete(topics, allocator)
		delete(tasks, allocator)
		return {}, false
	}
	copy(topics, g.topics)
	copy(tasks, g.tasks)
	copy(comments, g.comments)
	out.topics, out.tasks, out.comments = topics, tasks, comments
	return out, true
}

grant_equal :: proc(a, b: ^Grant) -> bool {
	if a.active != b.active || a.principal != b.principal || a.epoch != b.epoch {return false}
	if len(a.topics) != len(b.topics) || len(a.tasks) != len(b.tasks) || len(a.comments) != len(b.comments) {return false}
	for t, i in a.topics {
		if t != b.topics[i] {return false}
	}
	for t, i in a.tasks {
		if t != b.tasks[i] {return false}
	}
	for c, i in a.comments {
		if c != b.comments[i] {return false}
	}
	return true
}
