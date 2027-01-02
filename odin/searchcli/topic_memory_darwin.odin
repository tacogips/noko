#+build darwin
package searchcli

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:sys/posix"
import hako "../../vendor/hako/search"
import rt "../retrieval"
import si "../searchindex"
import pol "../searchindex/policy"
import tm "../topicmemory"
import wb "../workboard"

@(private) TOPIC_INDEX_CHILD :: "topic-memory-index-v1"

@(private)
Topic_Run :: struct {
	parsed: ^Parsed,
	host: ^Host,
	allocator: mem.Allocator,
	out_fd: i32,
	failure: Failure,
	projection: tm.Projection,
	parent_id, child_id: tm.Directory_ID,
	path: string,
}

@(private)
Topic_Row :: struct {
	doc: si.Doc,
	topic: wb.Topic_ID,
}

@(private)
run_topic_memory_index :: proc(parsed: ^Parsed, fd: i32, a: mem.Allocator, host: ^Host) -> Failure {
	restrict: tm.Restriction
	redactor: tm.Redactor
	if host != nil {
		if host.topic_memory_allows == nil {return .Denied}
		restrict = {host.data, host.topic_memory_allows}
		redactor = host.topic_memory_redactor
	}
	r := Topic_Run{parsed = parsed, host = host, allocator = a, out_fd = fd}
	b := &parsed.topic_memory
	result := tm.with_projection(b.dir, b.bot, b.grants[:b.count], restrict, redactor, &r, topic_projection_use, a)
	if r.failure != .None {return r.failure}
	switch result {
	case .None: return .None
	case .Denied: return .Denied
	case .Allocation: return .Allocation
	case .Limit: return .Too_Large
	case .Stale: return .Stale
	case .Missing: return .Missing
	case .Unsafe: return .Inaccessible
	case .Busy: return .Busy
	case .Corrupt: return .Corrupt
	case .Uncertain: return .Uncertain
	case .Usage, .Invalid, .Conflict, .IO: return .Source
	}
	return .Source
}

@(private)
topic_projection_use :: proc(data: rawptr, view: tm.Projection) -> tm.Failure {
	run := (^Topic_Run)(data)
	run.projection = view
	run.failure = topic_index_action(run)
	run.projection = {}
	return .None if run.failure == .None else .IO
}

@(private)
topic_index_notify :: proc(r: ^Topic_Run, phase: Phase) {
	if r.host != nil && r.host.phase != nil {r.host.phase(r.host.data, phase)}
}

@(private)
topic_index_cancelled :: proc(data: rawptr) -> bool {
	r := (^Topic_Run)(data)
	if r.host == nil {return false}
	local := Run{host = r.host}
	return cancelled(&local)
}

@(private)
topic_index_recheck :: proc(data: rawptr) -> bool {
	r := (^Topic_Run)(data)
	return !topic_index_cancelled(r) &&
	       tm.directory_current(r.parsed.index_dir, r.parent_id) &&
	       tm.directory_current(r.path, r.child_id) &&
	       r.projection.current(r.projection.pin)
}

@(private)
topic_index_fault :: proc(data: rawptr, phase: si.Phase) -> bool {
	r := (^Topic_Run)(data)
	if phase == .Before_Rename {topic_index_notify(r, .Before_Publish)}
	return r.host != nil && r.host.index_fail != nil && r.host.index_fail(r.host.data, phase)
}

@(private)
hash_number :: proc(c: ^sha2.Context_256, n: u64) {
	wire := u64le(n)
	sha2.update(c, (cast(^[8]u8)&wire)^[:])
}

@(private)
hash_text :: proc(c: ^sha2.Context_256, text: string) {
	hash_number(c, u64(len(text)))
	sha2.update(c, transmute([]u8)text)
}

@(private)
hex_digest :: proc(bytes: [32]u8, out: ^[64]u8) {
	alphabet := "0123456789abcdef"
	for byte, i in bytes {
		out[2*i] = alphabet[byte >> 4]
		out[2*i+1] = alphabet[byte & 15]
	}
}

@(private)
topic_vector :: proc(view: tm.Projection) -> (vector: pol.Vector, topics_hex: [64]u8) {
	vector.present[0] = true
	vector.principal = u64(view.bot)
	set_hash, image_hash: sha2.Context_256
	sha2.init_256(&set_hash)
	sha2.init_256(&image_hash)
	hash_number(&image_hash, view.source.device)
	hash_number(&image_hash, view.source.inode)
	hash_number(&image_hash, u64(view.bot))
	for selected in view.selected {
		id := selected.grant.topic
		name := wb.topic_string(&id)
		hash_text(&set_hash, name)
		hash_text(&image_hash, name)
		p := u64(selected.grant.revision)
		hash_number(&image_hash, p)
		hash_number(&image_hash, selected.revision)
		hash_number(&image_hash, selected.version)
		digest := selected.document_digest
		sha2.update(&image_hash, digest[:])
		vector.epoch = max(vector.epoch, p)
		vector.version[0] = max(vector.version[0], selected.revision)
	}
	set_digest: [32]u8
	sha2.final(&set_hash, set_digest[:])
	hex_digest(set_digest, &topics_hex)
	sha2.final(&image_hash, vector.image[0][:])
	return
}

@(private)
topic_key :: proc(view: tm.Projection, topic, id: string, section: tm.Section, out: ^[64]u8) {
	sha: sha2.Context_256
	sha2.init_256(&sha)
	hash_text(&sha, TOPIC_INDEX_CHILD)
	hash_number(&sha, view.source.device)
	hash_number(&sha, view.source.inode)
	hash_number(&sha, u64(view.bot))
	hash_text(&sha, topic)
	hash_number(&sha, u64(section))
	hash_text(&sha, id)
	digest: [32]u8
	sha2.final(&sha, digest[:])
	hex_digest(digest, out)
}

@(private)
topic_index_action :: proc(r: ^Topic_Run) -> Failure {
	if topic_index_cancelled(r) {return .Interrupted}
	topic_index_notify(r, .Locked)
	view := r.projection
	vector, topics_hex := topic_vector(view)
	identity_buf: [256]u8
	identity := fmt.bprintf(identity_buf[:], "%s %d %d %d %s",
	                        TOPIC_INDEX_CHILD, view.source.device, view.source.inode, u64(view.bot), string(topics_hex[:]))
	count, bytes := 0, 0
	for selected in view.selected {
		count += len(selected.entries)
		for entry in selected.entries {bytes += len(entry.id)+len(entry.text)+64+size_of(Topic_Row)+size_of(si.Doc)}
	}
	if r.host != nil && r.host.quota > 0 && bytes > r.host.quota {return .Too_Large}
	rows, row_error := make([]Topic_Row, count, r.allocator)
	if row_error != nil {return .Allocation}
	defer delete(rows, r.allocator)
	keys, key_error := make([][64]u8, count, r.allocator)
	if key_error != nil {return .Allocation}
	defer delete(keys, r.allocator)
	i := 0
	for selected in view.selected {
		topic := selected.grant.topic
		for entry in selected.entries {
			topic_key(view, wb.topic_string(&topic), entry.id, entry.section, &keys[i])
			rows[i] = Topic_Row{{string(keys[i][:]), entry.id, entry.text}, topic}
			i += 1
		}
	}
	slice.sort_by(rows, proc(a, b: Topic_Row) -> bool {return a.doc.key < b.doc.key})
	for k in 1..<len(rows) {
		if rows[k-1].doc.key == rows[k].doc.key {return .Mismatch}
	}
	topic_index_notify(r, .Captured)
	if !view.current(view.pin) {return .Stale}
	parent, failure := tm.open_directory(r.parsed.index_dir)
	if failure != .None {return .Missing_Index if failure == .Missing else .Inaccessible}
	f := topic_index_child(r, parent, vector, identity, rows)
	if posix.close(posix.FD(parent)) != .OK && f == .None {return .Source}
	return f
}

@(private)
topic_index_child :: proc(r: ^Topic_Run, parent: i32, vector: pol.Vector, identity: string, rows: []Topic_Row) -> Failure {
	id, ok := tm.directory_id(parent)
	if !ok || id == r.projection.source || id == r.projection.memory {return .Inaccessible}
	r.parent_id = id
	index := r.parsed.index_dir
	path_buf: [tm.MAX_PATH+1]u8
	if len(index)+1+len(TOPIC_INDEX_CHILD) > tm.MAX_PATH {return .Inaccessible}
	n := copy(path_buf[:], index)
	path_buf[n] = '/'
	n += 1
	n += copy(path_buf[n:], TOPIC_INDEX_CHILD)
	r.path = string(path_buf[:n])
	defer r.path = ""
	child, f := tm.open_child(parent, TOPIC_INDEX_CHILD, r.parsed.action == .Rebuild)
	if f != .None {return .Missing_Index if f == .Missing else .Inaccessible}
	result := topic_index_locked(r, child, vector, identity, rows)
	if posix.close(posix.FD(child)) != .OK && result == .None {return .Source}
	return result
}

@(private)
topic_index_locked :: proc(r: ^Topic_Run, child: i32, vector: pol.Vector, identity: string, rows: []Topic_Row) -> Failure {
	id, ok := tm.directory_id(child)
	if !ok || id == r.projection.source || id == r.projection.memory {return .Inaccessible}
	r.child_id = id
	dir := si.Dir{child, r.path}
	if !topic_index_recheck(r) {return .Stale}
	if r.parsed.action == .Query {return topic_query(r, dir, vector, identity, rows)}

	docs, err := make([]si.Doc, len(rows), r.allocator)
	if err != nil {return .Allocation}
	defer delete(docs, r.allocator)
	for row, i in rows {docs[i] = row.doc}
	target := si.Target{vector = vector, identity = identity, field_scalars = tm.MAX_FIELD, docs = docs}
	hooks := si.Hooks{
		data = r, fail = topic_index_fault, recheck = topic_index_recheck,
		before_install = topic_index_recheck, cancelled = topic_index_cancelled,
	}
	rep, f := si.rebuild(dir, &target, &hooks, r.allocator)
	if f != .None {return index_failure(f)}
	report: [256]u8
	text: string
	if r.parsed.request.output == .Json {
		text = fmt.bprintf(report[:],
			"{{\"action\":\"rebuild\",\"generation\":%d,\"docs\":%d,\"upserted\":%d,\"removed\":%d,\"unchanged\":%v,\"bytes\":%d}}\n",
			rep.generation, rep.docs, rep.upserted, rep.removed, rep.unchanged, rep.bytes)
	} else {
		text = fmt.bprintf(report[:], "rebuilt generation %d docs %d upserted %d removed %d bytes %d\n",
		                   rep.generation, rep.docs, rep.upserted, rep.removed, rep.bytes)
	}
	if !topic_index_recheck(r) {return .Stale}
	return .None if write_all(r.out_fd, text) else .Source
}

@(private)
topic_query :: proc(r: ^Topic_Run, dir: si.Dir, vector: pol.Vector, identity: string, rows: []Topic_Row) -> Failure {
	reader, rf := si.open_reader(dir, r.allocator)
	if rf != .None {return index_failure(rf)}
	defer si.reader_close(reader)
	info := si.reader_info(reader)
	head := pol.Head{true, info.generation, info.vector}
	want := [pol.SOURCES]bool{true, false}
	if si.reader_identity(reader) != identity || info.docs != len(rows) || info.vector.present != want ||
	   pol.read_verdict(head, vector, want, true) != .Allow {return .Mismatch}
	for row in rows {
		if !topic_hit_allowed(reader, row.doc) {return .Mismatch}
	}
	if vf := si.reader_verify(reader); vf != .None {return index_failure(vf)}
	topic_index_notify(r, .Built)
	if !topic_index_recheck(r) {return .Stale}
	index, f := si.reader_index(reader, .Literal)
	if f != .None {return index_failure(f)}
	encoded, ok := rt.encode_literal(r.parsed.request.query, r.allocator)
	if !ok {return .Too_Large}
	defer delete(encoded, r.allocator)
	hits, hf := hako.query(index, hako.Query{scope = si.SCOPE, kind = .Document, text = encoded, limit = r.parsed.request.limit})
	if hf != .None {return engine_failure(hf)}
	defer hako.free_hits(hits)
	output: [dynamic]u8
	output.allocator = r.allocator
	defer delete(output)
	if f := render_topic_hits(r, &output, reader, rows, hits); f != .None {return f}

	topic_index_notify(r, .Before_Publish)
	if vf := si.reader_verify(reader); vf != .None {return index_failure(vf)}
	now, _ := topic_vector(r.projection)
	if pol.read_verdict(head, now, want, true) != .Allow || !topic_index_recheck(r) {return .Mismatch}
	return .None if write_all(r.out_fd, string(output[:])) else .Source
}

@(private)
topic_hit_allowed :: proc(reader: ^si.Reader, doc: si.Doc) -> bool {
	fingerprint, found := si.reader_lookup(reader, doc.key)
	return pol.hit_allowed(found, fingerprint == si.fingerprint(doc.title, doc.body), true)
}

@(private)
find_topic_row :: proc(rows: []Topic_Row, key: string) -> int {
	lo, hi := 0, len(rows)
	for lo < hi {
		mid := lo+(hi-lo)/2
		if rows[mid].doc.key == key {return mid}
		if rows[mid].doc.key < key {lo = mid+1} else {hi = mid}
	}
	return -1
}

@(private)
topic_put :: proc(out: ^[dynamic]u8, s: string) -> bool {
	_, err := append(out, ..transmute([]u8)s)
	return err == nil
}

@(private)
render_topic_hits :: proc(r: ^Topic_Run, out: ^[dynamic]u8, reader: ^si.Reader, rows: []Topic_Row, hits: []hako.Hit) -> Failure {
	json := r.parsed.request.output == .Json
	if json && !topic_put(out, "{\"results\":[") {return .Allocation}
	for hit, rank in hits {
		i := find_topic_row(rows, hit.record.key.id)
		if i < 0 || !topic_hit_allowed(reader, rows[i].doc) {return .Mismatch}
		row := rows[i]
		field := row.doc.title if hit.field == .Title else row.doc.body
		snippet, ok := rt.hit_snippet(hit, field, .Literal, r.allocator)
		if !ok {return .Allocation}
		defer delete(snippet, r.allocator)
		buf: [128]u8
		topic := wb.topic_string(&row.topic)
		if json {
			if rank > 0 && !topic_put(out, ",") {return .Allocation}
			if !topic_put(out, fmt.bprintf(buf[:], "{{\"rank\":%d,\"topic\":\"%s\",\"id\":", rank+1, topic)) ||
			   tm.escape_json(out, row.doc.title, 2*1024*1024) != .None ||
			   !topic_put(out, ",\"snippet\":") ||
			   tm.escape_json(out, snippet, 2*1024*1024) != .None ||
			   !topic_put(out, "}") {return .Allocation}
		} else {
			if !topic_put(out, fmt.bprintf(buf[:], "%d\t%s\t", rank+1, topic)) ||
			   tm.escape_json(out, row.doc.title, 2*1024*1024) != .None ||
			   !topic_put(out, "\t") || tm.escape_json(out, snippet, 2*1024*1024) != .None ||
			   !topic_put(out, "\n") {return .Allocation}
		}
	}
	if json && !topic_put(out, "]}\n") {return .Allocation}
	return .None
}
