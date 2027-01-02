#+build darwin
package imagenative

import "core:strings"
import dd "../../desktopdelivery"
import di ".."

@(private)
Approval_Parent_Action :: enum u8 {
	Invalid, Candidate_Create, Work_Create, Work_Remove, Copy_Create, Exclusive_Rename,
}

@(private)
Approval_Delta :: struct {
	effect: di.Effect,
	action: Approval_Parent_Action,
	subject: Held_Metadata_Pin,
	before, after: Held_File_Stamp,
}

@(private)
Approval_Parent_Chain :: struct {
	initial: Held_File_Stamp,
	count: u8,
	deltas: [4]Approval_Delta,
	final: Held_File_Stamp,
}

@(private = "file")
Approval_Parent_Row :: struct {
	effect: di.Effect,
	action: Approval_Parent_Action,
	origin: int, // first row containing this subject
}

@(private = "file")
approval_parents_rows :: proc(op: Engine_Operation) -> ([4]Approval_Parent_Row, u8) {
	switch op {
	case .Produce:
		return {{.Private_Copy, .Candidate_Create, 0}, {.Sign_Storage, .Work_Create, 1},
		        {.Detach_Production, .Work_Remove, 1}, {}}, 3
	case .Verify:
		return {{.Candidate_Image, .Work_Create, 0}, {.Detach_Candidate, .Work_Remove, 0}, {}, {}}, 2
	case .Handoff:
		return {{.Copy_Records, .Copy_Create, 0}, {.Copy_Image, .Work_Create, 1},
		        {.Detach_Copy, .Work_Remove, 1}, {.Move, .Exclusive_Rename, 0}}, 4
	case .Invalid:
	}
	return {}, 0
}

@(private = "file")
APPROVAL_PARENTS_DELTA_WIDTH :: 619

@(private)
approval_parents_width :: proc(op: Engine_Operation) -> int {
	_, count := approval_parents_rows(op)
	if count == 0 do return 0
	return 197 + int(count) * APPROVAL_PARENTS_DELTA_WIDTH
}

@(private = "file")
approval_parents_grant_valid :: proc(grant: Engine_Grant) -> bool {
	// Validate the supplied grant's shape without consulting its clock or owner.
	c := Approval_Cursor{limit = 255 + 255}
	approval_grant_fields(&c, grant)
	if c.bad do return false
	for prefix in ([3]string{"candidate-", "copy-", "work-"}) {
		leaf := grant.destination.leaf
		if len(leaf) >= len(prefix) && strings.equal_fold(leaf[:len(prefix)], prefix) do return false
	}
	return true
}

@(private = "file")
approval_parents_subject_valid :: proc(pin: Held_Metadata_Pin, action: Approval_Parent_Action, grant: Engine_Grant) -> bool {
	prefix: string
	id := grant.attempt
	switch action {
	case .Candidate_Create: prefix = "candidate-"
	case .Copy_Create, .Exclusive_Rename: prefix = "copy-"
	case .Work_Create, .Work_Remove: prefix, id = "work-", grant.nonce
	case .Invalid: return false
	}
	hex: [32]u8
	binding := Held_Metadata_Binding{
		run = grant.run, attempt = grant.attempt, request = grant.request,
		root = grant.parent, parent = grant.parent, kind = .Directory,
	}
	n := copy(binding.slot[:], prefix)
	copy(binding.slot[n:], tool_id_hex(id, &hex))
	return pin.binding == binding
}

@(private = "file")
approval_parents_stats_valid :: proc(before, after: Held_File_Stamp, action: Approval_Parent_Action) -> bool {
	// Widen first so neither end of Darwin's link-count range can wrap.
	links_before, links_after := int(before.links), int(after.links)
	switch action {
	case .Candidate_Create, .Work_Create, .Copy_Create:
		if links_after != links_before + 1 do return false
	case .Work_Remove:
		if links_after != links_before - 1 do return false
	case .Exclusive_Rename:
		if links_after != links_before do return false
	case .Invalid:
		return false
	}
	stable := after
	stable.length, stable.links = before.length, before.links
	stable.modified, stable.changed = before.modified, before.changed
	return stable == before
}

@(private = "file")
approval_parents_delta_fields :: proc(c: ^Approval_Cursor, value: Approval_Delta) -> Approval_Delta {
	return {
		approval_enum(c, value.effect), approval_enum(c, value.action),
		approval_pin_fields(c, value.subject),
		approval_pin_fields(c, value.before), approval_pin_fields(c, value.after),
	}
}

// Walk precisely one Parents value at the cursor's current offset. The
// enclosing record supplies the grant independently of these bytes. The
// caller still checks the independent P stats, listing and actual mutations
// (including both rename edges) and binds the values to authenticated custody.
@(private)
approval_parents_fields :: proc(c: ^Approval_Cursor, value: Approval_Parent_Chain, grant: Engine_Grant) -> Approval_Parent_Chain {
	rows, count := approval_parents_rows(grant.operation)
	if c.bad || count == 0 || !approval_parents_grant_valid(grant) {
		c.bad = true
		return {}
	}
	chain: Approval_Parent_Chain
	chain.initial = approval_pin_fields(c, value.initial)
	chain.count = approval_uint(c, value.count)
	mode := transmute(type_of(chain.initial.mode))u16(0o040700)
	if chain.count != count || chain.initial.id != grant.parent || chain.initial.mode != mode {
		c.bad = true
		return {}
	}

	previous := chain.initial
	for row, i in rows[:count] {
		d := approval_parents_delta_fields(c, value.deltas[i])
		if c.bad || d.effect != row.effect || d.action != row.action || d.before != previous ||
		   !approval_parents_subject_valid(d.subject, row.action, grant) ||
		   !approval_parents_stats_valid(d.before, d.after, row.action) ||
		   (row.origin != i && d.subject != chain.deltas[row.origin].subject) {
			c.bad = true
			return {}
		}
		chain.deltas[i] = d
		previous = d.after
	}
	// Candidate and copy are still present when their operation creates work.
	if grant.operation != .Verify && chain.deltas[0].subject.identity.id == chain.deltas[1].subject.identity.id {
		c.bad = true
		return {}
	}
	for i in int(count)..<len(value.deltas) {
		if value.deltas[i] != {} {
			c.bad = true
			return {}
		}
	}
	chain.final = approval_pin_fields(c, value.final)
	if c.bad || chain.final != previous {
		c.bad = true
		return {}
	}
	return chain
}

// A nil destination measures after validation. The output must be disjoint
// from the grant's destination leaf, which is borrowed for this call only.
@(private)
approval_parents_encode :: proc(buffer: []u8, value: Approval_Parent_Chain, grant: Engine_Grant) -> (int, dd.Error) {
	width := approval_parents_width(grant.operation)
	count := Approval_Cursor{limit = width}
	approval_parents_fields(&count, value, grant)
	if count.bad || count.at != width do return 0, .Record
	if buffer == nil do return width, .None
	if len(buffer) < width do return 0, .Bounds
	c := Approval_Cursor{output = buffer, limit = width}
	approval_parents_fields(&c, value, grant)
	if c.bad || c.at != width do return 0, .Record
	return width, .None
}

// The decoded chain has no borrowed fields.
@(private)
approval_parents_decode :: proc(bytes: []u8, grant: Engine_Grant) -> (Approval_Parent_Chain, dd.Error) {
	width := approval_parents_width(grant.operation)
	if width == 0 do return {}, .Record
	if len(bytes) > width do return {}, .Bounds
	if len(bytes) < width do return {}, .Record
	c := Approval_Cursor{input = bytes, reading = true, limit = width}
	value := approval_parents_fields(&c, {}, grant)
	if c.bad || c.at != width do return {}, .Record
	c = {input = bytes, comparing = true, limit = width}
	approval_parents_fields(&c, value, grant)
	if c.bad || c.at != width do return {}, .Record
	return value, .None
}
