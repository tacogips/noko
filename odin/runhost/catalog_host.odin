package runhost

import fr "../flowrun"

// Narrow host boundary for a durable catalog start. runhost never imports the
// catalog, SQLite or Hako. cmd/noko supplies three callbacks over one opaque
// context. The context holds the selection under the catalog writer lock and
// the shared snapshot pin from `begin` until `release`.
//
// Contract for the adapter
//   begin     Takes the catalog writer, checks the exact expected live key and
//             lends the verified key, the exact loaded bytes and both digests.
//             On any status but .Ok it has already released everything.
//   revalidate Rechecks owner, authority and the expected live head. It does
//             not wait, launch or emit output.
//   release   Closes SQLite, releases the writer and root ownership, finishes
//             the selection once and wipes its own copies. It reports failure.
// After a successful begin runhost calls release exactly once on every exit.
// Lock order is catalog then runstore, and release comes after st.create.

Catalog_Status :: enum u8 {
	Ok,
	Usage,
	Unauthorized,
	Conflict,
	Missing,
	Busy,
	Corrupt,
	Denied,
	Limit,
	Out_Of_Memory,
	Io,
}

// Everything is borrowed from the adapter until release.
Catalog_Selected :: struct {
	coord:    Catalog_Coord,
	source:   []u8,
	revision: [32]u8,
	instance: [32]u8,
}

Catalog_Host :: struct {
	ctx:        rawptr,
	begin:      proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status,
	revalidate: proc(ctx: rawptr) -> Catalog_Status,
	release:    proc(ctx: rawptr) -> bool,
}

catalog_host_complete :: proc(h: ^Catalog_Host) -> bool {
	return h != nil && h.begin != nil && h.revalidate != nil && h.release != nil
}

// Stable report code for each refusal.
@(private)
catalog_status_code :: proc "contextless" (c: Catalog_Status) -> string {
	switch c {
	case .Ok: return ""
	case .Usage: return "usage"
	case .Unauthorized: return "unauthorized"
	case .Conflict: return "conflict"
	case .Missing: return "missing"
	case .Busy: return "busy"
	case .Corrupt: return "corrupt"
	case .Denied: return "denied"
	case .Limit: return "limit"
	case .Out_Of_Memory: return "out_of_memory"
	case .Io: return "io"
	}
	return "internal"
}

@(private)
catalog_coordinates_match :: proc(got, want: Catalog_Coord) -> bool {
	return catalog_coord_valid(got) && got == want
}

@(private)
catalog_source_bounded :: proc(source: []u8) -> bool {
	return len(source) > 0 && len(source) <= fr.MAX_INPUT_BYTES
}

@(private)
catalog_admission_matches :: proc(ad: ^Admitted, id: string, source: []u8, revision, instance: [32]u8) -> bool {
	return admitted_id_is(ad, id) && ad.revision == revision &&
		ad.instance == instance && sha256(source) == revision
}

// Runhost-owned copy of the borrowed selection. Called once, right after a
// successful begin. On a refusal the code names it and release is still owed.
@(private)
catalog_select :: proc(s: ^Session) -> string {
	h := s.cat
	sel: Catalog_Selected
	status := h.begin(h.ctx, &sel)
	if status != .Ok {
		return catalog_status_code(status)
	}
	s.cat_live = true
	want := s.req.snapshot
	if !catalog_coordinates_match(sel.coord, want) {
		return "internal_validate"
	}
	n, ok := catalog_snapshot_encode(sel.coord, &s.cat_snap)
	if !ok {
		return "internal_validate"
	}
	s.cat_snap_n = n
	s.cat_revision = sel.revision
	s.cat_instance = sel.instance
	if !catalog_source_bounded(sel.source) {
		return "limit"
	}
	backing, err := make([]u8, len(sel.source), s.a)
	if err != nil {
		return "out_of_memory"
	}
	copy(backing, sel.source)
	s.source_backing = backing
	s.source = backing
	return ""
}

// Checks the compiled plan against the selected digest pair and ID.
@(private)
catalog_plan_matches :: proc(s: ^Session) -> bool {
	c, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
	if !ok {
		return false
	}
	return catalog_admission_matches(&s.admitted, c.id, s.source, s.cat_revision, s.cat_instance)
}

// Releases the selection once. Safe on every exit path.
@(private)
catalog_release :: proc(s: ^Session) -> bool {
	if !s.cat_live || s.cat == nil {
		return true
	}
	s.cat_live = false
	return s.cat.release(s.cat.ctx)
}
