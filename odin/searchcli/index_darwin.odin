#+build darwin
package searchcli

// The explicit persistent index actions. Sources, grants, eligibility and
// hydration stay here and stay identical to disposable search. The index only
// stores the eligible projection and the exact vector it was built from. A
// query ranks inside the persisted file only when the whole corpus equals the
// eligible set of the request. Otherwise it copies the verified eligible keys
// into one temporary index, so no excluded row reaches a statistic or a limit.

import "core:c"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import hako "../../vendor/hako/search"
import kn "../knowledge"
import rt "../retrieval"
import si "../searchindex"
import policy "../searchindex/policy"

Index_Result :: struct {
	action:  Index_Action,
	report:  si.Report, // rebuild and sync
	info:    si.Info, // status
	current: policy.Vector, // status: what the stores hold now
	want:    [policy.SOURCES]bool,
	fresh:   [policy.SOURCES]bool,
	grant:   bool, // status: principal and epoch still match
	rows:    Results, // query
}

index_result_release :: proc(r: ^Index_Result) {
	results_release(&r.rows)
	r^ = {}
}

@(private)
index_failure :: proc "contextless" (f: si.Failure) -> Failure {
	switch f {
	case .None: return .None
	case .Invalid: return .Source
	case .Busy: return .Busy
	case .Missing: return .Missing_Index
	case .Corrupt: return .Corrupt
	case .Inaccessible: return .Inaccessible
	case .Stale: return .Stale
	case .Refused: return .Mismatch
	case .Interrupted: return .Interrupted
	case .Allocation: return .Allocation
	case .Too_Large: return .Too_Large
	case .Engine: return .Engine
	case .Uncertain: return .Uncertain
	}
	return .Source
}

// Exact fingerprint of the committed image the pin holds.
@(private)
image_fingerprint :: proc(p: ^Pinned, name: cstring) -> (out: [32]u8, ok: bool) {
	fd := i32(posix.openat(posix.FD(p.dir_fd), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return {}, false}
	defer posix.close(posix.FD(fd))
	id := fd_ident(fd)
	if !id.ok || id.dev != p.img_dev || id.ino != p.img_ino || id.size != p.img_size {return {}, false}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [64 * 1024]u8
	total: u64
	for total < id.size {
		span := int(min(u64(len(chunk)), id.size - total))
		got := 0
		retries := 0
		for got < span {
			n := posix.read(posix.FD(fd), raw_data(chunk[got:span]), c.size_t(uint(span - got)))
			if n < 0 {
				if sc_errno()^ != EINTR || retries >= MAX_STAT_RETRIES {return {}, false}
				retries += 1
				continue
			}
			if n == 0 {return {}, false}
			got += int(n)
		}
		sha2.update(&ctx, chunk[:span])
		total += u64(span)
	}
	sha2.final(&ctx, out[:])
	return out, true
}

// The vector of the requested sources at this capture.
@(private)
capture_vector :: proc(r: ^Run) -> (v: policy.Vector, f: Failure) {
	v.principal, v.epoch = r.auth.principal, r.auth.epoch
	if r.want[SOURCE_BOARD] {
		fp, ok := image_fingerprint(&r.pins[SOURCE_BOARD], BOARD_IMAGE)
		if !ok {return {}, .Stale}
		v.present[SOURCE_BOARD], v.version[SOURCE_BOARD], v.image[SOURCE_BOARD] = true, r.bversion, fp
	}
	if r.want[SOURCE_NOTES] {
		fp, ok := image_fingerprint(&r.pins[SOURCE_NOTES], NOTES_IMAGE)
		if !ok {return {}, .Stale}
		v.present[SOURCE_NOTES], v.version[SOURCE_NOTES], v.image[SOURCE_NOTES] = true, r.nversion, fp
	}
	return v, .None
}

// One line per source: the binding and the directory identity. A copied or
// rebound directory never matches. Sources are joined by a newline.
@(private)
identity_of :: proc(r: ^Run, allocator: mem.Allocator) -> (string, bool) {
	b := strings.builder_make(allocator)
	defer strings.builder_destroy(&b)
	if bind, ok := r.host.bindings.board.?; ok && r.want[SOURCE_BOARD] {
		fmt.sbprintf(&b, "board %q %d %d", bind.topic, r.pins[SOURCE_BOARD].dir_dev, r.pins[SOURCE_BOARD].dir_ino)
	} else {
		strings.write_string(&b, "board -")
	}
	strings.write_byte(&b, '\n')
	if bind, ok := r.host.bindings.notes.?; ok && r.want[SOURCE_NOTES] {
		topic := "-"
		if t, tok := bind.topic.?; tok {topic = t}
		fmt.sbprintf(&b, "notes %q %q %q %d %d", bind.library, bind.notebook, topic, r.pins[SOURCE_NOTES].dir_dev, r.pins[SOURCE_NOTES].dir_ino)
	} else {
		strings.write_string(&b, "notes -")
	}
	text := strings.to_string(b)
	buf, err := make([]u8, len(text), allocator)
	if err != .None {return "", false}
	copy(buf, text)
	return string(buf), true
}

// The requested sources must name exactly what the generation was built for.
@(private)
identity_covers :: proc(built, now: string, want: [policy.SOURCES]bool) -> bool {
	b0, b1, bok := split_identity(built)
	n0, n1, nok := split_identity(now)
	if !bok || !nok {return false}
	if want[SOURCE_BOARD] && b0 != n0 {return false}
	if want[SOURCE_NOTES] && b1 != n1 {return false}
	return true
}

@(private)
split_identity :: proc(s: string) -> (first, second: string, ok: bool) {
	at := strings.index_byte(s, '\n')
	if at < 0 {return "", "", false}
	return s[:at], s[at + 1:], true
}

// Collected rows in binary key order for set operations.
@(private)
sort_collected :: proc(rows: []Collected) {
	slice.sort_by(rows, proc(a, b: Collected) -> bool {return a.key < b.key})
}

@(private)
find_collected :: proc(rows: []Collected, key: string) -> int {
	lo, hi := 0, len(rows)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		switch {
		case rows[mid].key < key: lo = mid + 1
		case rows[mid].key > key: hi = mid
		case: return mid
		}
	}
	return -1
}

// Shared capture of both index and search runs: bindings are validated, both
// stores are locked and pinned, snapshots and the grant are captured.
@(private)
index_capture :: proc(rn: ^Run, dir_fd: i32) -> Failure {
	if f := open_sources(rn); f != .None {return f}
	// The index may never share a directory with a source.
	idir := fd_ident(dir_fd)
	if !idir.ok {return .Inaccessible}
	for i in 0 ..< SOURCE_COUNT {
		if rn.pins[i].used && rn.pins[i].dir_dev == idir.dev && rn.pins[i].dir_ino == idir.ino {return .Inaccessible}
	}
	notify(rn, .Locked)
	if cancelled(rn) {return .Interrupted}
	if f := load_snapshots(rn); f != .None {return f}
	auth, af := authority_for(rn, rn.have_b ? &rn.bstate : nil)
	if af != .None {return af}
	rn.auth, rn.have_auth = auth, true
	notify(rn, .Captured)
	return .None
}

@(private)
index_hook_recheck :: proc(data: rawptr) -> bool {
	r := (^Run)(data)
	return recheck(r) == .None
}

@(private)
index_hook_cancelled :: proc(data: rawptr) -> bool {
	return cancelled((^Run)(data))
}

@(private)
index_hook_fail :: proc(data: rawptr, p: si.Phase) -> bool {
	r := (^Run)(data)
	return r.host.index_fail != nil && r.host.index_fail(r.host.data, p)
}

// Execute one index action. The host's bindings name the stores; req only
// narrows a query. Results are caller-owned and valid after return.
execute_index :: proc(host: ^Host, action: Index_Action, req: Request, index_path: string, allocator := context.allocator) -> (res: Index_Result, f: Failure) {
	context.allocator = allocator
	rq := req
	if action == .Query && !request_valid(&rq) {return {}, .Usage}
	if action == .None {return {}, .Usage}
	rn := Run{host = host, req = &rq, collect = true, rows = make([dynamic]Collected, allocator)}
	defer run_release(&rn)
	rn.budget.max = host.quota if host.quota > 0 else DEFAULT_QUOTA
	rn.want = {scope_needs_board(rq.scope), scope_needs_notes(rq.scope)}
	if cancelled(&rn) {return {}, .Interrupted}

	dfd, wf := walk_dir(index_path)
	if wf != .None {return {}, wf == .Missing ? Failure.Missing_Index : wf}
	defer posix.close(posix.FD(dfd))
	dir := si.Dir{fd = dfd, path = index_path}
	if df := si.dir_checked(dir); df != .None {return {}, index_failure(df)}

	if f = index_capture(&rn, dfd); f != .None {return {}, f}
	vector: policy.Vector
	if vector, f = capture_vector(&rn); f != .None {return {}, f}
	identity, iok := identity_of(&rn, allocator)
	if !iok {return {}, .Allocation}
	defer if len(identity) > 0 {delete(identity, allocator)}

	res.action = action
	res.want = rn.want
	res.current = vector
	switch action {
	case .Rebuild, .Sync:
		if f = walk_rows(&rn); f != .None {return {}, f}
		docs, derr := make([]si.Doc, len(rn.rows), allocator)
		if derr != .None {return {}, .Allocation}
		defer delete(docs, allocator)
		for row, i in rn.rows {docs[i] = si.Doc{key = row.key, title = row.title, body = row.body}}
		target := si.Target{vector = vector, identity = identity, field_scalars = kn.MAX_MARKDOWN, docs = docs}
		hooks := si.Hooks{data = &rn, fail = index_hook_fail, recheck = index_hook_recheck, cancelled = index_hook_cancelled}
		rep: si.Report
		sf: si.Failure
		if action == .Rebuild {
			rep, sf = si.rebuild(dir, &target, &hooks, allocator)
		} else {
			rep, sf = si.sync(dir, &target, &hooks, allocator)
		}
		if sf != .None {return {}, index_failure(sf)}
		res.report = rep
		return res, .None
	case .Status:
		info, built, stf := si.status(dir, allocator)
		if stf != .None {return {}, index_failure(stf)}
		if len(built) > 0 {delete(built, allocator)}
		res.info = info
		res.grant = info.vector.principal == vector.principal && info.vector.epoch == vector.epoch
		for i in 0 ..< policy.SOURCES {
			res.fresh[i] = rn.want[i] && info.vector.present[i] && info.vector.version[i] == vector.version[i] && info.vector.image[i] == vector.image[i]
		}
		if cancelled(&rn) {return {}, .Interrupted}
		if v := recheck(&rn); v != .None {return {}, v}
		return res, .None
	case .Query:
		return query_index(&rn, dir, vector, identity, allocator)
	case .None:
	}
	return {}, .Usage
}

@(private)
query_index :: proc(rn: ^Run, dir: si.Dir, vector: policy.Vector, identity: string, allocator: mem.Allocator) -> (res: Index_Result, f: Failure) {
	rq := rn.req
	res.action = .Query
	reader, rf := si.open_reader(dir, allocator)
	if rf != .None {return {}, index_failure(rf)}
	defer si.reader_close(reader)
	info := si.reader_info(reader)
	head := policy.Head{exists = true, generation = info.generation, vector = info.vector}
	// First check, before any row is ranked or any snippet is built.
	switch policy.read_verdict(head, vector, rn.want, rn.auth.active) {
	case .Allow:
	case .Missing: return {}, .Missing_Index
	case .Revoked: return {}, .Denied
	case .Widening, .Stale: return {}, .Mismatch
	}
	if !identity_covers(si.reader_identity(reader), identity, rn.want) {return {}, .Mismatch}

	// The eligible rows of this request, walked from the same snapshots.
	if f = walk_rows(rn); f != .None {return {}, f}
	sort_collected(rn.rows[:])
	keys, kerr := make([]string, len(rn.rows), allocator)
	if kerr != .None {return {}, .Allocation}
	defer delete(keys, allocator)
	for row, i in rn.rows {
		if i > 0 && rn.rows[i - 1].key == row.key {return {}, .Engine}
		fp, found := si.reader_lookup(reader, row.key)
		if !policy.hit_allowed(found, found && fp == si.fingerprint(row.title, row.body), true) {return {}, .Mismatch}
		keys[i] = row.key
	}
	if f = index_failure(si.reader_verify(reader)); f != .None {return {}, f}
	notify(rn, .Built)
	if cancelled(rn) {return {}, .Interrupted}

	mode := si.Mode.Word if rq.mode == .Word else si.Mode.Literal
	ix: ^hako.Index
	whole := len(rn.rows) == info.docs
	if whole {
		persisted, pf := si.reader_index(reader, mode)
		if pf != .None {return {}, index_failure(pf)}
		ix = persisted
	} else {
		subset, sf := si.reader_subset(reader, mode, keys)
		if sf != .None {return {}, index_failure(sf)}
		ix = subset
	}
	defer if !whole {hako.close(ix)}

	query_text := rq.query
	encoded: string
	if rq.mode == .Literal {
		enc, ok := rt.encode_literal(rq.query, allocator)
		if !ok {return {}, .Too_Large}
		encoded, query_text = enc, enc
	}
	defer if rq.mode == .Literal && len(encoded) > 0 {delete(encoded, allocator)}
	hits, herr := hako.query(ix, hako.Query{scope = si.SCOPE, kind = .Document, text = query_text, relaxed = false, limit = rq.limit})
	if herr != .None {return {}, engine_failure(herr)}
	defer hako.free_hits(hits)
	if cancelled(rn) {return {}, .Interrupted}

	staged, hf := hydrate(rn, hits, allocator)
	if hf != .None {return {}, hf}
	for row in staged.rows {
		at := find_collected(rn.rows[:], row.doc_key)
		fp, found := si.reader_lookup(reader, row.doc_key)
		same := at >= 0 && found && fp == si.fingerprint(rn.rows[at].title, rn.rows[at].body)
		if !policy.hit_allowed(found, same, at >= 0) {
			results_release(&staged)
			return {}, .Mismatch
		}
	}
	notify(rn, .Before_Publish)
	// Second check under the same pins: files, sources, authority, cancellation.
	if rv := si.reader_verify(reader); rv != .None {
		results_release(&staged)
		return {}, index_failure(rv)
	}
	if v := recheck(rn); v != .None {
		results_release(&staged)
		return {}, v
	}
	if policy.read_verdict(head, vector, rn.want, rn.auth.active) != .Allow {
		results_release(&staged)
		return {}, .Mismatch
	}
	res.rows = staged
	return res, .None
}
