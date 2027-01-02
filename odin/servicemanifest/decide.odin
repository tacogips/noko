package servicemanifest

import "core:mem"
import "core:strings"

Request :: struct {
	requested:       Scopes, // a request can only narrow the ceiling
	has_requested:   bool,
	id:              string, // empty selects every visible row
	executable_only: bool,
}

find_row :: proc(c: ^Catalog, id: string) -> (index: int, ok: bool) {
	for r, i in c.rows {
		if r.id == id {return i, true}
	}
	return -1, false
}

// Rows whose entire required set is covered by the effective scopes. Positions refer to
// c.rows, which is already in stable ID order. The result is owned by the caller.
discover :: proc(c: ^Catalog, ceiling: Scopes, req: Request, allocator := context.allocator) -> (out: []int, err: Error) {
	if .Discover not_in ceiling {return nil, .Denied}
	if req.has_requested && req.requested - ceiling != {} {return nil, .Not_Granted}
	effective := req.has_requested ? req.requested : ceiling
	if req.id != "" {
		i, ok := find_row(c, req.id)
		if !ok {return nil, .Unknown_Id}
		if c.rows[i].required - effective != {} {return nil, .Denied}
		if req.executable_only && c.rows[i].availability != .Executable {return nil, .Unknown_Id}
		res, e := make([]int, 1, allocator)
		if e != nil {return nil, .Out_Of_Memory}
		res[0] = i
		return res, .None
	}
	list, e := make([]int, len(c.rows), allocator)
	if e != nil {return nil, .Out_Of_Memory}
	n := 0
	for r, i in c.rows {
		if r.required - effective != {} {continue}
		if req.executable_only && r.availability != .Executable {continue}
		list[n] = i
		n += 1
	}
	return list[:n], .None
}

Decision :: enum u8 {
	Eligible,
	Denied,
	Stale,
	External,
	Unavailable,
}

// Facts for the pure decision. All come from freshly compiled material.
Current :: struct {
	commitment: Digest,
	granted:    Scopes,
	required:   Scopes,
	trusted:    bool, // origin matched a host pin or is shipped
	builtin:    bool,
	supported:  bool, // platform and route match
}

// The whole eligibility rule. A selected commitment qualifies only when the current
// tuple has the same commitment, covers the required scopes, comes from a trusted
// origin and is a shipped supported connector.
decide :: proc "contextless" (selected: Digest, cur: Current) -> Decision {
	if cur.required - cur.granted != {} {return .Denied}
	if selected != cur.commitment {return .Stale}
	if !cur.trusted {return .Stale}
	if !cur.builtin {return .External}
	if !cur.supported {return .Unavailable}
	return .Eligible
}

// A selection pins one row of one revision under one grant set. It carries a copy of the
// ID only to look the row up again, never as authority.
Selection :: struct {
	id:         string,
	commitment: Digest,
	alloc:      mem.Allocator,
}

select :: proc(c: ^Catalog, id: string, granted: Scopes, allocator := context.allocator) -> (s: Selection, err: Error) {
	i, ok := find_row(c, id)
	if !ok {return {}, .Unknown_Id}
	r := c.rows[i]
	if .Discover not_in granted || r.required - granted != {} {return {}, .Denied}
	dup, e := strings.clone(r.id, allocator)
	if e != nil {return {}, .Out_Of_Memory}
	return Selection{id = dup,commitment = commitment(c.revision, r.digest, granted), alloc = allocator}, .None
}

release :: proc(s: ^Selection) {
	delete(s.id, s.alloc)
	s^ = {}
}

// Recheck a selection against a freshly compiled catalog and the grants now in force.
// A missing row is stale. Nothing is dispatched.
recheck :: proc(s: Selection, fresh: ^Catalog, granted: Scopes) -> Decision {
	i, ok := find_row(fresh, s.id)
	if !ok {return .Stale}
	r := fresh.rows[i]
	return decide(
		s.commitment,
		Current {
			commitment = commitment(fresh.revision, r.digest, granted),
			granted = granted,
			required = r.required,
			trusted = true,
			builtin = r.origin == .Builtin,
			supported = r.availability == .Executable,
		},
	)
}
