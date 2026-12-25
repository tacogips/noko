package webeditor

// Workflow drafts: states, limits and guards of docs/migration/noko-workflow-draft.md.
// The store owns every kept document. It has no lock; one thread uses it.

import "core:mem"

DRAFTS :: 16
DRAFT_TURNS :: 2
DRAFT_MAX :: 524_288
ISSUE_MAX :: 512

Draft_State :: enum u8 {
	None,
	Running,
	Ready,
	Rejected,
	Failed,
	Discarded,
	Saved,
}

draft_state_text :: proc(s: Draft_State) -> string {
	switch s {
	case .None: return "none"
	case .Running: return "running"
	case .Ready: return "ready"
	case .Rejected: return "rejected"
	case .Failed: return "failed"
	case .Discarded: return "discarded"
	case .Saved: return "saved"
	}
	return "none"
}

Issue_Text :: struct {
	buf: [ISSUE_MAX]u8,
	n:   int,
}

issue_text :: proc(s: string) -> (out: Issue_Text) {
	out.n = copy(out.buf[:], s)
	return out
}

// One judged result. document is allocated with the store's allocator.
Checked :: struct {
	state:    Draft_State, // Ready, Rejected or Failed
	document: []u8,
	issue:    Issue_Text, // Rejected only
	reason:   string, // Failed only, static
	editable: bool, // the editor can copy and launch it
}

Draft :: struct {
	id:       Token,
	source:   Small,
	state:    Draft_State,
	live:     bool, // an agent turn still owns this slot
	serial:   u64,
	revision: Revision, // valid when Ready, Rejected or Saved
	using checked: struct {
		document: []u8, // owned
		issue:    Issue_Text,
		reason:   string,
		editable: bool,
	},
}

Draft_Store :: struct {
	drafts:    [DRAFTS]Draft,
	capacity:  int,
	turns:     int,
	serial:    u64,
	profile:   string, // borrowed for the life of the store
	allocator: mem.Allocator,
}

draft_store_init :: proc(s: ^Draft_Store, profile: string, capacity, turns: int, allocator: mem.Allocator) {
	s^ = {capacity = clamp(capacity, 0, DRAFTS), turns = turns, profile = profile, allocator = allocator}
}

@(private)
draft_forget :: proc(s: ^Draft_Store, d: ^Draft) {
	delete(d.document, s.allocator)
	d.checked = {}
	d.revision = {}
}

draft_store_destroy :: proc(s: ^Draft_Store) {
	for &d in s.drafts {
		draft_forget(s, &d)
		d = {}
	}
}

// The slot for a new draft. Changes nothing, so a refused launch loses nothing.
draft_room :: proc(s: ^Draft_Store) -> (slot: int, status: Status) {
	live: u64
	slot = -1
	for &d, i in s.drafts[:s.capacity] {
		if d.live {
			live += 1
			continue
		}
		switch d.state {
		case .Running, .Ready, .Rejected: continue
		case .None, .Failed, .Discarded, .Saved:
		}
		if slot < 0 || d.serial < s.drafts[slot].serial {slot = i}
	}
	if slot < 0 || !fits(live, 1, u64(s.turns)) {return -1, .Unavailable}
	return slot, .Ok
}

// Record a started turn in the slot that draft_room returned.
draft_begin :: proc(s: ^Draft_Store, slot: int, id: Token, source: string) {
	d := &s.drafts[slot]
	draft_forget(s, d)
	s.serial += 1
	d^ = {id = id, source = small(source), state = .Running, live = true, serial = s.serial}
}

draft_find :: proc(s: ^Draft_Store, id: string) -> (slot: int, ok: bool) {
	for &d, i in s.drafts[:s.capacity] {
		if d.state != .None && string(d.id[:]) == id {return i, true}
	}
	return -1, false
}

@(private)
draft_keep :: proc(s: ^Draft_Store, d: ^Draft, c: Checked) {
	draft_forget(s, d)
	d.state = c.state
	d.document, d.issue, d.reason, d.editable = c.document, c.issue, c.reason, c.editable
	if c.state != .Failed {d.revision = source_revision(s.profile, text(&d.source), d.document)}
}

// The turn of slot ended and its worker is gone. True when the store took c.
// Otherwise the draft was discarded, nothing changes and the caller frees c.
draft_finish :: proc(s: ^Draft_Store, slot: int, c: Checked) -> bool {
	d := &s.drafts[slot]
	d.live = false
	if d.state != .Running {return false}
	draft_keep(s, d, c)
	return true
}

@(private)
draft_guard :: proc(d: ^Draft, expected: string) -> Status {
	if d.state != .Ready && d.state != .Rejected {return .Conflict}
	if string(d.revision[:]) != expected {return .Conflict}
	return .Ok
}

// Replace the document by a judged hand edit. The store owns c only on Ok.
draft_edit :: proc(s: ^Draft_Store, slot: int, expected: string, c: Checked) -> Status {
	d := &s.drafts[slot]
	if status := draft_guard(d, expected); status != .Ok {return status}
	if c.state != .Ready && c.state != .Rejected {return .Unavailable}
	draft_keep(s, d, c)
	return .Ok
}

draft_save_check :: proc(s: ^Draft_Store, slot: int, expected: string) -> Status {
	d := &s.drafts[slot]
	if status := draft_guard(d, expected); status != .Ok {return status}
	if d.state != .Ready {return .Unsupported}
	return .Ok
}

// The source is visible on disk, durable or not.
draft_saved :: proc(s: ^Draft_Store, slot: int) {
	s.drafts[slot].state = .Saved
}

// cancel asks the caller to stop the running turn of this slot.
draft_discard :: proc(s: ^Draft_Store, slot: int) -> (cancel: bool, status: Status) {
	d := &s.drafts[slot]
	if d.state == .Saved {return false, .Conflict}
	draft_forget(s, d)
	d.state = .Discarded
	return d.live, .Ok
}
