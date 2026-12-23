// Pure decisions of `noko storage compact`: candidate selection, checked page
// estimates, apply admission and result transitions. This package performs no
// filesystem, process or database effect. The Darwin adapter in
// odin/storagecompact/local calls these same procedures, and so does the replay
// runner of the Quint model. See docs/migration/noko-storage-compaction.md.
package storagecompact

import "core:slice"
import "core:strings"
import ds "../doctorstorage"

PAGE_SIZE_MIN :: u64(512)
PAGE_SIZE_MAX :: u64(65536)
// A checkpointed write-ahead database is measured from a private memory copy.
MAX_IMAGE_BYTES :: u64(256 << 20)
DATABASE_SUFFIXES :: [2]string{".db", ".sqlite"}

Refusal :: enum u8 {
	None,
	Config_Binding,
	Base_Path,
	Unsafe,
	Active_Journal,
	Journal_Mode,
	Corrupt,
	Changed,
	Busy,
	Not_Requested,
	Limit,
	Overflow,
	Allocation,
	Sqlite,
	Cleanup,
	Output,
}

refusal_name :: proc(r: Refusal) -> string {
	switch r {
	case .None: return "none"
	case .Config_Binding: return "runtime configuration cannot be bound"
	case .Base_Path: return "unsafe base path"
	case .Unsafe: return "refused unsafe file or directory"
	case .Active_Journal: return "refused active journal state"
	case .Journal_Mode: return "unsupported journal mode"
	case .Corrupt: return "corrupt database"
	case .Changed: return "store changed"
	case .Busy: return "database is in use"
	case .Not_Requested: return "apply was not requested"
	case .Limit: return "limit exceeded"
	case .Overflow: return "size overflow"
	case .Allocation: return "allocation failed"
	case .Sqlite: return "database engine failed"
	case .Cleanup: return "cleanup failed"
	case .Output: return "writing the result failed"
	}
	return "unknown"
}

// Identity and safety facts of one file. Any difference is drift.
Identity :: struct {
	dev, ino, size, links:  u64,
	uid, mode:              u32,
	modified_ns, changed_ns: i64,
}

// Native values as SQLite and fstat reported them, before any narrowing.
Raw :: struct {
	bytes:                                 u64,
	page_count, freelist_count, page_size: i64,
}

Estimate :: struct {
	bytes, reclaimable_bytes, page_count, freelist_count: u64,
}

checked_mul :: proc(a, b: u64) -> (u64, bool) {
	if a != 0 && b > max(u64) / a {return 0, false}
	return a * b, true
}

// Counts fit u32, pages are positive, free pages never exceed pages, the page
// size is a power of two and pages times size equals the observed bytes.
estimate :: proc(raw: Raw) -> (Estimate, Refusal) {
	if raw.page_count < 0 || raw.freelist_count < 0 || raw.page_size < 0 {return {}, .Corrupt}
	pages, free, size := u64(raw.page_count), u64(raw.freelist_count), u64(raw.page_size)
	if pages > u64(max(u32)) || free > u64(max(u32)) {return {}, .Overflow}
	if pages == 0 || free > pages {return {}, .Corrupt}
	if size < PAGE_SIZE_MIN || size > PAGE_SIZE_MAX || size & (size - 1) != 0 {return {}, .Corrupt}
	total, total_ok := checked_mul(pages, size)
	reclaimable, free_ok := checked_mul(free, size)
	if !total_ok || !free_ok {return {}, .Overflow}
	if total != raw.bytes {return {}, .Corrupt}
	return Estimate{raw.bytes, reclaimable, pages, free}, .None
}

// A nonempty stem and an exact lowercase suffix.
database_name :: proc(name: string) -> bool {
	for suffix in DATABASE_SUFFIXES {
		if len(name) > len(suffix) && strings.has_suffix(name, suffix) {return true}
	}
	return false
}

Candidate :: struct {
	path: string,
	id:   Identity,
	tag:  int, // caller's index of the parent facts
}

// Component order, then identity, so equal spellings are adjacent.
@(private)
candidate_before :: proc(a, b: Candidate) -> bool {
	return ds.path_compare(a.path, b.path) < 0
}

// Sort by path and collapse repeated files by device and inode. The first
// sorted spelling is retained. Disagreeing observations of one file are
// refused. `scratch` must hold len(candidates) entries.
select :: proc(candidates: []Candidate, scratch: []int) -> (kept: int, refusal: Refusal) {
	if len(scratch) < len(candidates) {return 0, .Limit}
	slice.stable_sort_by(candidates, candidate_before)
	// Indices ordered by identity, then by sorted position.
	order := scratch[:len(candidates)]
	for &o, i in order {o = i}
	context.user_ptr = raw_data(candidates)
	slice.sort_by(order, proc(a, b: int) -> bool {
		items := ([^]Candidate)(context.user_ptr)
		x, y := items[a].id, items[b].id
		if x.dev != y.dev {return x.dev < y.dev}
		if x.ino != y.ino {return x.ino < y.ino}
		return a < b
	})
	first := 0
	for i in 1 ..< len(order) {
		x, y := candidates[order[first]], candidates[order[i]]
		if x.id.dev != y.id.dev || x.id.ino != y.id.ino {
			first = i
			continue
		}
		if x.id != y.id {return 0, .Changed}
		candidates[order[i]].path = ""
	}
	for c in candidates {
		if c.path == "" {continue}
		candidates[kept] = c
		kept += 1
	}
	return kept, .None
}

Lock :: enum u8 {
	Unheld,
	Exclusive,
	Busy,
}

// One vacuum needs an explicit apply, unchanged evidence and either a retained
// exclusive lock or the explicit live permission.
may_vacuum :: proc(apply, allow_live, unchanged: bool, lock: Lock) -> Refusal {
	if !apply {return .Not_Requested}
	if !unchanged {return .Changed}
	if !allow_live && lock != .Exclusive {return .Busy}
	return .None
}

Phase :: enum u8 {
	Measuring,
	Ready,
	Issuing,
	Done,
	Failed,
}

// Progress of one command. The first refusal is terminal.
Run :: struct {
	apply, allow_live:        bool,
	phase:                    Phase,
	refusal:                  Refusal,
	measured, issued, completed: int,
}

run_new :: proc(apply, allow_live: bool) -> Run {
	return Run{apply = apply, allow_live = allow_live}
}

run_fail :: proc(r: ^Run, why: Refusal) {
	if r.phase == .Failed || r.phase == .Done {return}
	r.phase, r.refusal = .Failed, why
}

run_measure :: proc(r: ^Run, raw: Raw) -> (Estimate, Refusal) {
	if r.phase != .Measuring {return {}, .Changed if r.refusal == .None else r.refusal}
	e, why := estimate(raw)
	if why != .None {
		run_fail(r, why)
		return {}, why
	}
	r.measured += 1
	return e, .None
}

// Every measurement is finished. A plan is complete here.
run_seal :: proc(r: ^Run) {
	if r.phase != .Measuring {return}
	r.phase = .Ready if r.apply && r.measured > 0 else .Done
}

// Admit the next vacuum. A refusal is terminal and nothing is issued.
run_issue :: proc(r: ^Run, unchanged: bool, lock: Lock) -> Refusal {
	if r.phase == .Failed {return r.refusal}
	if !r.apply {return .Not_Requested}
	if r.phase != .Ready {return .Changed}
	why := may_vacuum(r.apply, r.allow_live, unchanged, lock)
	if why != .None {
		run_fail(r, why)
		return why
	}
	r.phase = .Issuing
	r.issued += 1
	return .None
}

// Record the size measured after a successful vacuum of the same file.
run_complete :: proc(r: ^Run, same_file: bool) -> Refusal {
	if r.phase != .Issuing {return .Changed if r.refusal == .None else r.refusal}
	if !same_file {
		run_fail(r, .Changed)
		return .Changed
	}
	r.completed += 1
	r.phase = .Done if r.completed == r.measured else .Ready
	return .None
}
