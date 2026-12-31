package x

import "core:crypto/hash"
import "core:mem"
import "core:strconv"
import "core:sys/posix"
import store "../intentstore"
import soc "../soceffects"
import "spec"

Reader_Cache_Kind :: enum u8 {Invalid, Author, Usage}

Reader_Cache_Access :: struct {
	file: Reader_Local_File,
	read, write: Local_Capability,
	kind: Reader_Cache_Kind,
	scope: string,
	gate: Reader_Local_Gate,
	probe: Reader_Replace_Probe,
}

Reader_Cache_Snapshot :: struct {
	version, namespace: soc.Digest,
	rows: []soc.JSON_Node,
	serial: u64,
	observed: i64,
}

Reader_Cache_Commit :: struct {
	author, usage: soc.Category,
}

@(private)
READER_CACHE_MAX_ROWS :: 10000
@(private)
READER_CACHE_SKEW :: 300

@(private)
reader_cache_parameters :: proc(kind: Reader_Cache_Kind) -> (int, i64, spec.Secondary_Right, spec.Secondary_Right) {
	switch kind {
	case .Author: return 512*1024, 30*86400, .Cache_Author_Read, .Cache_Author_Write
	case .Usage: return 10*1024*1024, 35*86400, .Cache_Usage_Read, .Cache_Usage_Write
	case .Invalid: return 0, 0, .Invalid, .Invalid
	}
	return 0, 0, .Invalid, .Invalid
}

@(private)
reader_cache_namespace :: proc(input: ^Reader_Cache_Access) -> soc.Digest {
	h: hash.Context
	digest_init(&h, "noko.x.reader.cache.v1")
	frame_bytes(&h, input.file.owner[:])
	frame_bytes(&h, input.read.generation[:])
	frame(&h, input.read.account)
	frame(&h, input.file.root.path)
	frame(&h, input.file.leaf)
	frame(&h, input.scope)
	frame_number(&h, u64(input.kind))
	return finish(&h)
}

@(private)
reader_cache_access :: proc(input: ^Reader_Cache_Access, update: bool) -> bool {
	if input == nil || !reader_scope_valid(input.scope) {return false}
	_, _, read, write := reader_cache_parameters(input.kind)
	if read == .Invalid || !reader_local_valid(input.file, input.read, read) ||
	   input.read.limits.response_bytes == 0 {return false}
	if update {
		if !reader_local_valid(input.file, input.write, write) || input.write.account != input.read.account ||
		   input.write.generation != input.read.generation || input.write.limits.request_bytes == 0 {return false}
	}
	return true
}

@(private)
reader_cache_integer :: proc(node: soc.JSON_Node, name: string) -> (u64, bool) {
	field, present := member_kind(node, name, .Number)
	if !present {return 0, false}
	read: int
	n, valid := strconv.parse_u64(field.text, 10, &read)
	return n, valid && read == len(field.text)
}

@(private)
reader_cache_timestamp :: proc(node: soc.JSON_Node, key: string, now: i64) -> (i64, bool) {
	n, ok := reader_cache_integer(node, key)
	if !ok || n == 0 || n > u64(max(i64)) || n > u64(now)+READER_CACHE_SKEW {return 0, false}
	return i64(n), true
}

@(private)
reader_cache_author :: proc(node: soc.JSON_Node) -> (string, bool) {
	id, found := member_kind(node, "id", .String)
	if !found || !spec.digits(id.text, 19) {return "", false}
	username, exists := member_kind(node, "username", .String)
	if !exists || !spec.clean(username.text, 15) {return "", false}
	for c in transmute([]u8)username.text {
		if c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {continue}
		return "", false
	}
	if name, present := soc.json_member(node, "name"); present &&
	   name.kind != .Null && (name.kind != .String || len(name.text) > 1024) {return "", false}
	return id.text, true
}

@(private)
reader_cache_row_valid :: proc(row: soc.JSON_Node, kind: Reader_Cache_Kind, now: i64) -> bool {
	if _, checked := reader_cache_timestamp(row, "at", now); !checked {return false}
	if kind == .Author {
		node, present := member_kind(row, "author", .Object)
		_, ok := reader_cache_author(node)
		return present && ok
	}
	requests, requests_ok := reader_cache_integer(row, "requests")
	bytes, bytes_ok := reader_cache_integer(row, "responseBytes")
	return requests_ok && requests > 0 && requests <= 1002 && bytes_ok && bytes <= u64(spec.MAX_JSON_BYTES)*requests
}

@(private)
reader_cache_read :: proc(input: ^Reader_Cache_Access, leaf: cstring, now: i64,
                          a: mem.Allocator) -> (Reader_Cache_Snapshot, soc.Category) {
	file := input.file
	size_limit, _, _, _ := reader_cache_parameters(input.kind)
	maximum := int(min(u64(size_limit), input.read.limits.response_bytes))
	if !reader_local_current(file, input.read, input.gate, u64(maximum)) ||
	   !store.private_directory(file.root.root) {return {}, .Denied}
	namespace := reader_cache_namespace(input)
	payload, status := reader_read_file(file.root.root, leaf, maximum, a)
	#partial switch status {
	case .Missing:
		if !reader_local_current(file, input.read, input.gate, 0) {return {}, .Denied}
		return {namespace = namespace}, .Complete
	case .Limit:
		return {}, .Partial
	case .Uncertain:
		return {}, .Unsent
	}
	bounds := soc.json_bounds(size_limit)
	bounds.members = READER_CACHE_MAX_ROWS
	doc, parsed := soc.decode_json(string(payload), bounds, a)
	if parsed != .Valid || doc.kind != .Object || len(doc.items) != 4 {return {}, .Partial}
	identity, present := member_kind(doc, "namespace", .String)
	read_namespace: soc.Digest
	if !present || !decode_fixed(identity.text, read_namespace[:]) || read_namespace != namespace {return {}, .Denied}
	serial, serial_ok := reader_cache_integer(doc, "version")
	observed, observed_ok := reader_cache_timestamp(doc, "updatedAt", now)
	rows, rows_ok := member_kind(doc, "rows", .Array)
	if !serial_ok || serial == 0 || !observed_ok || !rows_ok || len(rows.items) > READER_CACHE_MAX_ROWS {return {}, .Partial}
	for row in rows.items {
		if !reader_cache_row_valid(row, input.kind, now) {return {}, .Partial}
	}
	if !reader_local_current(file, input.read, input.gate, u64(len(payload))) {return {}, .Denied}
	return {reader_record_digest(payload), namespace, rows.items, serial, observed}, .Complete
}

// Run before provider I/O. This is a lock-free snapshot of an atomically
// replaced file. The version and namespace must be passed unchanged to the
// later commit. Entries older than the cache's TTL are omitted from the view.
reader_cache_open :: proc(input: Reader_Cache_Access, now: i64, a: mem.Allocator) -> (Reader_Cache_Snapshot, soc.Category) {
	input := input
	if now <= 0 || !reader_cache_access(&input, false) {return {}, .Denied}
	leaf: [181]u8
	view, status := reader_cache_read(&input, reader_leaf(input.file.leaf, leaf[:]), now, a)
	if status != .Complete {return {}, status}
	_, ttl, _, _ := reader_cache_parameters(input.kind)
	n := 0
	for row in view.rows {
		stamp, _ := reader_cache_timestamp(row, "at", now)
		if now - stamp <= ttl {
			view.rows[n] = row
			n += 1
		}
	}
	view.rows = view.rows[:n]
	return view, status
}

@(private)
reader_cache_author_row :: proc(out: ^Buffer, node: soc.JSON_Node, now: i64) {
	put(out, "{\"at\":")
	write_value(out, u64(now))
	put(out, ",\"author\":")
	_ = projection_fields(out, node, {{"id","id"}, {"username","username"}, {"name","name"}})
	put(out, "}")
}

@(private)
reader_cache_bytes :: proc(input: ^Reader_Cache_Access, live_view: Reader_Cache_Snapshot, reports: []Read_Report,
                            accepted: []int, now: i64, a: mem.Allocator) -> (string, bool) {
	limit, ttl, _, _ := reader_cache_parameters(input.kind)
	out := buffer_start(int(min(u64(limit), input.write.limits.request_bytes)), a)
	put(&out, "{\"namespace\":")
	hex: [64]u8
	digest_hex(live_view.namespace, &hex)
	// digest_hex is shared with v1 approval rendering. Store the lowercase
	// spelling required by the exact cache decoder.
	for &c in hex {if c >= 'A' && c <= 'F' {c += 'a'-'A'}}
	quoted(&out, string(hex[:]))
	put(&out, ",\"version\":")
	write_value(&out, live_view.serial + 1)
	put(&out, ",\"updatedAt\":")
	write_value(&out, u64(now))
	put(&out, ",\"rows\":[")
	n := 0
	seen: map[string]bool
	seen.allocator = a
	if input.kind == .Author {
		for ordinal in accepted {
			for author in reports[ordinal].author_delta {
				id, ok := reader_cache_author(author)
				if !ok {return "", false}
				if _, exists := seen[id]; exists {continue}
				if _, err := map_insert(&seen, id, true); err != nil {return "", false}
				if n == READER_CACHE_MAX_ROWS || out.failed {return "", false}
				if n != 0 {put(&out, ",")}
				reader_cache_author_row(&out, author, now)
				n += 1
			}
		}
	} else {
		for report in reports {
			usage := report.usage
			if usage.requests == 0 {
				if usage.response_bytes != 0 {return "", false}
				continue
			}
			if usage.requests > 1002 || usage.response_bytes > u64(spec.MAX_JSON_BYTES)*u64(usage.requests) ||
			   n == READER_CACHE_MAX_ROWS || out.failed {return "", false}
			if n != 0 {put(&out, ",")}
			put(&out, "{\"at\":")
			write_value(&out, u64(now))
			put(&out, ",\"requests\":")
			write_value(&out, u64(usage.requests))
			put(&out, ",\"responseBytes\":")
			write_value(&out, usage.response_bytes)
			put(&out, "}")
			n += 1
		}
	}
	if n == 0 {return "", !out.failed}
	for row in live_view.rows {
		stamp, _ := reader_cache_timestamp(row, "at", now)
		if now - stamp > ttl {continue}
		if input.kind == .Author {
			node, _ := soc.json_member(row, "author")
			id, _ := reader_cache_author(node)
			if _, found := seen[id]; found {continue}
		}
		if n == READER_CACHE_MAX_ROWS || out.failed {return "", false}
		put(&out, ",")
		write_node(&out, row)
		n += 1
	}
	put(&out, "]}")
	return buffer_text(&out), !out.failed
}

@(private)
reader_cache_commit_one :: proc(input: ^Reader_Cache_Access, prior: Reader_Cache_Snapshot, reports: []Read_Report,
                                 accepted: []int, now: i64, a: mem.Allocator) -> soc.Category {
	if input == nil {return .Invalid}
	if now <= 0 || !reader_cache_access(input, true) || prior.namespace != reader_cache_namespace(input) ||
	   !reader_local_current(input.file, input.write, input.gate, 0) {return .Denied}
	changed := false
	if input.kind == .Author {
		for ordinal in accepted {
			if len(reports[ordinal].author_delta) != 0 {changed = true; break}
		}
	} else {
		for report in reports {
			if report.usage.requests != 0 || report.usage.response_bytes != 0 {changed = true; break}
		}
	}
	if !changed {return .Complete}
	dir := input.file.root.root
	lock_name: [len(".x-cache-lock-")+180+1]u8
	start := copy(lock_name[:], ".x-cache-lock-")
	name := reader_leaf(input.file.leaf, lock_name[start:])
	if name == nil {return .Invalid}
	lock := store.lock_private(dir, cstring(&lock_name[0]))
	if lock < 0 {return .Unsent}
	result := reader_cache_locked(input, prior, reports, accepted, now, a)
	if posix.close(lock) != .OK {return .Unknown}
	return result
}

@(private)
reader_cache_locked :: proc(input: ^Reader_Cache_Access, prior: Reader_Cache_Snapshot, reports: []Read_Report,
                              accepted: []int, now: i64, a: mem.Allocator) -> soc.Category {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, a, a)
	defer mem.dynamic_arena_destroy(&scratch)
	temp := mem.dynamic_arena_allocator(&scratch)
	leaf: [181]u8
	target := reader_leaf(input.file.leaf, leaf[:])
	current, status := reader_cache_read(input, target, now, temp)
	if status != .Complete {return status}
	if current.version != prior.version || current.serial != prior.serial || current.namespace != prior.namespace ||
	   current.serial == max(u64) || now < current.observed {return .Denied}
	bytes, encoded := reader_cache_bytes(input, current, reports, accepted, now, temp)
	if !encoded {return .Partial}
	if bytes == "" {return .Complete}
	return reader_replace(input.file.root.root, target, transmute([]u8)bytes, input.file, input.write, input.gate, input.probe)
}

// Zero-based accepted ordinals apply only to author deltas. Usage is
// committed independently for every logical attempt, including failed pages.
// Neither cache lock is held while calling the provider or the other cache.
commit_cache :: proc(author, usage: ^Reader_Cache_Access, prior_author, prior_usage: Reader_Cache_Snapshot,
                      reports: []Read_Report, accepted: []int, now: i64, a: mem.Allocator) -> Reader_Cache_Commit {
	if len(reports) > 1002 || len(accepted) > len(reports) {return {.Invalid, .Invalid}}
	if (author != nil && author.kind != .Author) || (usage != nil && usage.kind != .Usage) {
		return {.Invalid, .Invalid}
	}
	if author != nil && usage != nil && author.file.root.path == usage.file.root.path && author.file.leaf == usage.file.leaf {
		return {.Invalid, .Invalid}
	}
	seen: [1002]bool
	for ordinal in accepted {
		if ordinal < 0 || ordinal >= len(reports) || seen[ordinal] || reports[ordinal].provider_failure {
			return {.Invalid, .Invalid}
		}
		seen[ordinal] = true
	}
	return {
		reader_cache_commit_one(author, prior_author, reports, accepted, now, a),
		reader_cache_commit_one(usage, prior_usage, reports, nil, now, a),
	}
}
