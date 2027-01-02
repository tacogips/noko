package searchcli

import wb "../workboard"

// The pure publication, ordering and key decisions. execute calls exactly
// these procedures; proofs/Searchcli.lean states the same rules and
// replay/ drives them from model.qnt traces. No IO, allocation or clock.

// Test-only seeded defects for the negative controls. Empty in production.
MUTANT :: #config(SEARCHCLI_MUTANT, "")

SOURCE_BOARD :: 0 // board, then notes: the one lock and capture order
SOURCE_NOTES :: 1
SOURCE_COUNT :: 2

// What a final recheck found for one source, read under the held lock.
// complete is false when the source could not be read again at all.
Check :: struct {
	complete:     bool,
	active:       bool,
	path_same:    bool,
	image_same:   bool,
	version_same: bool,
	grant_same:   bool,
}

// Decide whether the staged union may be published. Every requested source must
// be present, active, complete and identical to what the ranking was built from;
// a cancellation that won, or any one failed half, aborts the whole union.
publish_verdict :: proc "contextless" (requested: [SOURCE_COUNT]bool, checks: [SOURCE_COUNT]Check, cancelled: bool) -> Failure {
	when MUTANT == "stale_publish" {
		// Seeded defect: a changed image no longer blocks publication.
		for i in 0 ..< SOURCE_COUNT {
			if requested[i] && !checks[i].complete {return .Source}
		}
		return .None
	} else when MUTANT == "grant_bypass" {
		// Seeded defect: an inactive principal is not checked.
		if cancelled {return .Interrupted}
		for i in 0 ..< SOURCE_COUNT {
			if requested[i] && !checks[i].complete {return .Source}
		}
		for i in 0 ..< SOURCE_COUNT {
			c := checks[i]
			if requested[i] && !(c.path_same && c.image_same && c.version_same && c.grant_same) {return .Stale}
		}
		return .None
	} else {
		if cancelled {return .Interrupted}
		for i in 0 ..< SOURCE_COUNT {
			if requested[i] && checks[i].complete && !checks[i].active {return .Denied}
		}
		for i in 0 ..< SOURCE_COUNT {
			if requested[i] && !checks[i].complete {return .Source}
		}
		for i in 0 ..< SOURCE_COUNT {
			c := checks[i]
			if requested[i] && !(c.path_same && c.image_same && c.version_same && c.grant_same) {return .Stale}
		}
		return .None
	}
}

// One-based rank of the zero-based position in the engine's order.
rank_of :: proc "contextless" (position: int) -> int {
	when MUTANT == "rank_zero" {
		return position // seeded defect: zero-based ranks
	} else {
		return position + 1
	}
}

// A ranking is valid when keys are distinct and ranks are exactly 1..n in order.
ranks_valid :: proc(rows: []Row) -> bool {
	for r, i in rows {
		if r.rank != i + 1 {return false}
		for j in 0 ..< i {
			if rows[j].doc_key == r.doc_key {return false}
		}
	}
	return true
}

Key_Kind :: enum u8 {
	Comment,
	Item,
	Note,
}

KEY_DIGITS :: 20
KEY_PREFIX := [Key_Kind]string {
	.Comment = "comment:",
	.Item    = "item:",
	.Note    = "note:",
}
KEY_PREFIX_MAX :: len("comment:")
KEY_MAX :: KEY_PREFIX_MAX + KEY_DIGITS

Key :: struct {
	buf: [KEY_MAX]u8,
	n:   int,
}

key_make :: proc "contextless" (kind: Key_Kind, id: u64) -> Key {
	k: Key
	k.n = copy(k.buf[:], KEY_PREFIX[kind])
	digits: [KEY_DIGITS]u8
	v := id
	for i := KEY_DIGITS - 1; i >= 0; i -= 1 {
		digits[i] = u8('0' + v % 10)
		v /= 10
	}
	copy(k.buf[k.n:], digits[:])
	k.n += KEY_DIGITS
	return k
}

key_string :: proc(k: ^Key) -> string {
	return string(k.buf[:k.n])
}

key_parse :: proc(text: string) -> (kind: Key_Kind, id: u64, ok: bool) {
	for k in Key_Kind {
		pre := KEY_PREFIX[k]
		if len(text) != len(pre) + KEY_DIGITS || text[:len(pre)] != pre {continue}
		v: u64
		for i in len(pre) ..< len(text) {
			c := text[i]
			if c < '0' || c > '9' {return {}, 0, false}
			d := u64(c - '0')
			if v > (max(u64) - d) / 10 {return {}, 0, false}
			v = v * 10 + d
		}
		return k, v, true
	}
	return {}, 0, false
}

// Topic filters. Nil never matches a named or board topic. A request topic
// with a leading "topic:" also matches the bare bound name.
Topic_Filter :: struct {
	unfiltered: bool, // no topic option
	topicless: bool,
	name:      string,
}

topic_alias :: proc "contextless" (name: string) -> string {
	PREFIX :: wb.TOPIC_PREFIX
	if len(name) > len(PREFIX) && name[:len(PREFIX)] == PREFIX {
		return name[len(PREFIX):]
	}
	return name
}

// bound is the source's topic: board topics are always named ("topic:slug").
filter_admits :: proc "contextless" (f: Topic_Filter, bound: Maybe(string), board: bool) -> bool {
	if f.unfiltered {return true}
	name, named := bound.?
	if f.topicless {return !named}
	if !named {return false}
	if f.name == name {return true}
	if board {
		// A board topic matches either spelling of its slug.
		return topic_alias(f.name) == topic_alias(name)
	}
	return topic_alias(f.name) == name && topic_alias(f.name) != f.name
}
