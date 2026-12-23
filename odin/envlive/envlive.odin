// Package envlive holds the process cache of live instance environment names
// (docs/migration/noko-environment-live-control.md, "One transition"). It keeps
// one slot per identity for one fixed target. It has no host, CLI, database,
// platform or provider imports. The caller serializes lookup through commit.
package envlive

import "core:mem"

NAMES_MAX :: 16
NAME_BYTES :: 64
IDENTITY_BYTES :: 128
BINDING_BYTES :: 193
CAPACITY_MAX :: 4096

Name :: struct {
	n: u8,
	b: [NAME_BYTES]u8,
}

// A bounded list of environment variable names. It never holds values.
Names :: struct {
	count: u8,
	items: [NAMES_MAX]Name,
}

// The immutable definition identity of one row, compared as bytes.
Binding :: [BINDING_BYTES]u8

Verb :: enum u8 {
	Status,
	Reload,
}

Reason :: enum u8 {
	None,
	Invalid,
	Revoked,
	Missing,
	Stale,
	Changed_Binding,
	Conflict,
	Exhausted,
	Capacity,
	Resource,
}

// One current read of one row. identity is borrowed for the call.
Observation :: struct {
	authority: bool,
	live:      bool,
	identity:  string,
	binding:   Binding,
	revision:  u64,
	names:     Names,
}

// names and generation are meaningful only when reason is None.
Outcome :: struct {
	reason:     Reason,
	generation: u64,
	names:      Names,
}

// A copy of one slot for observers.
Snapshot :: struct {
	published:  Names,
	seen_names: Names,
	generation: u64,
	seen:       u64,
}

// Opaque owner. Release with destroy.
Cache :: struct {
	state: rawptr,
}

@(private)
Slot :: struct {
	identity:   [IDENTITY_BYTES]u8,
	length:     int,
	binding:    Binding,
	seen:       u64,
	seen_names: Names,
	published:  Names,
	generation: u64,
}

@(private)
State :: struct {
	slots:     [dynamic]^Slot,
	capacity:  int,
	ceiling:   u64,
	allocator: mem.Allocator,
}

name_ok :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > NAME_BYTES || (s[0] >= '0' && s[0] <= '9') {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
		case: return false
		}
	}
	return true
}

name_string :: proc "contextless" (name: ^Name) -> string {
	return string(name.b[:min(int(name.n), NAME_BYTES)])
}

// Append one name. The caller supplies ascending byte order.
names_add :: proc "contextless" (names: ^Names, s: string) -> bool {
	if int(names.count) >= NAMES_MAX || !name_ok(s) {return false}
	slot := &names.items[names.count]
	slot^ = {}
	slot.n = u8(len(s))
	for i in 0 ..< len(s) {slot.b[i] = s[i]}
	names.count += 1
	return true
}

// Valid names, unique and in ascending byte order.
names_ok :: proc "contextless" (names: Names) -> bool {
	copied := names
	if int(copied.count) > NAMES_MAX {return false}
	previous: string
	for i in 0 ..< int(copied.count) {
		if int(copied.items[i].n) > NAME_BYTES {return false}
		current := name_string(&copied.items[i])
		if !name_ok(current) || (i > 0 && previous >= current) {return false}
		previous = current
	}
	return true
}

@(private)
identity_ok :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > IDENTITY_BYTES || s == "." || s == ".." {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-':
		case: return false
		}
	}
	return true
}

// ceiling is the highest publishable generation. Hosts keep the default.
create :: proc(capacity: int, ceiling := max(u64), allocator := context.allocator) -> (cache: Cache, ok: bool) {
	if capacity < 1 || capacity > CAPACITY_MAX || ceiling < 1 {return {}, false}
	state, err := new(State, allocator)
	if err != nil || state == nil {return {}, false}
	slots, slots_err := make([dynamic]^Slot, 0, 0, allocator)
	if slots_err != nil {
		free(state, allocator)
		return {}, false
	}
	state^ = {slots = slots, capacity = capacity, ceiling = ceiling, allocator = allocator}
	return {state = state}, true
}

destroy :: proc(cache: ^Cache) {
	state := (^State)(cache.state)
	if state == nil {return}
	for slot in state.slots {free(slot, state.allocator)}
	delete(state.slots)
	free(state, state.allocator)
	cache.state = nil
}

@(private)
find :: proc(state: ^State, identity: string) -> ^Slot {
	for slot in state.slots {
		if string(slot.identity[:slot.length]) == identity {return slot}
	}
	return nil
}

inspect :: proc(cache: Cache, identity: string) -> (snapshot: Snapshot, found: bool) {
	state := (^State)(cache.state)
	if state == nil {return {}, false}
	slot := find(state, identity)
	if slot == nil {return {}, false}
	return {slot.published, slot.seen_names, slot.generation, slot.seen}, true
}

// Decide and commit one admitted request. Every refusal leaves all slots and
// watermarks as they were.
apply :: proc(cache: ^Cache, verb: Verb, identity: string, row: Observation) -> Outcome {
	state := (^State)(cache.state)
	if state == nil {return {reason = .Resource}}
	if !row.authority {return {reason = .Revoked}}
	if !row.live {return {reason = .Missing}}
	if !identity_ok(identity) || row.identity != identity || row.revision == 0 || !names_ok(row.names) {
		return {reason = .Invalid}
	}
	slot := find(state, identity)
	generation: u64 = 0
	if verb == .Reload {generation = 1}
	published := row.names
	if slot != nil {
		if row.binding != slot.binding {return {reason = .Changed_Binding}}
		if row.revision < slot.seen {return {reason = .Stale}}
		if row.revision == slot.seen && row.names != slot.seen_names {return {reason = .Conflict}}
		if verb == .Reload && slot.generation >= state.ceiling {return {reason = .Exhausted}}
		generation = slot.generation
		if verb == .Reload {generation = slot.generation + 1}
		if verb == .Status {published = slot.published}
	} else {
		if len(state.slots) >= state.capacity {return {reason = .Capacity}}
		fresh, err := new(Slot, state.allocator)
		if err != nil || fresh == nil {return {reason = .Resource}}
		fresh.length = copy(fresh.identity[:], identity)
		if _, append_err := append(&state.slots, fresh); append_err != nil {
			free(fresh, state.allocator)
			return {reason = .Resource}
		}
		slot = fresh
	}
	// The single commit point.
	slot.binding = row.binding
	slot.seen = row.revision
	slot.seen_names = row.names
	slot.published = published
	slot.generation = generation
	return {reason = .None, generation = generation, names = published}
}
