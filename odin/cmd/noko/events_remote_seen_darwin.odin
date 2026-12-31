#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:sys/posix"
import evs "../../eventsserve"
import sch "../../eventschedules"

EES_REMOTE_SEEN_MAX :: 100_000
EES_REMOTE_WITNESS_MAX :: 1 << 20

Ees_Remote_Seen :: struct {
	hash, previous, previous_hash, semantic, log_generation, pins: string,
	records: int,
	batch: i64,
	witnesses: int, // array node within doc
	doc: evs.Doc,
}

@(private = "file")
ees_remote_seen_name :: proc(reader: ^Ees_Reader) -> (name: [72]u8) {
	copy(name[:], "seen-")
	copy(name[5:], reader.store.key[:64])
	return
}

ees_remote_seen_current :: proc(host: ^Ees_Sources, reader: ^Ees_Reader) -> bool {
	r := &reader.remote
	if !r.seen_open do return false
	name := ees_remote_seen_name(reader)
	named: posix.stat_t
	return posix.fstatat(posix.FD(host.dir), cstring(&name[0]), &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		sch.root_admitted(ees_meta(named)) && ees_same_file(named, r.seen_info) && ees_remote_no_acl(r.seen_dir)
}

ees_remote_seen_open :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint) -> bool {
	r := &reader.remote
	name := ees_remote_seen_name(reader)
	path := string(name[:69])
	fd, found := ees_source_open_path(host.dir, path, true)
	if found == .Absent && reader.store.data == nil {
		if posix.mkdirat(posix.FD(host.dir), cstring(&name[0]), {.IRUSR, .IWUSR, .IXUSR}) != .OK do return false
		fd, found = ees_source_open_path(host.dir, path, true)
		if found != .Ok || !rd_sync(host.dir) {
			if fd >= 0 do _ = posix.close(posix.FD(fd))
			return false
		}
	}
	if found != .Ok do return false
	r.seen_dir, r.seen_open = fd, true
	if posix.fstat(posix.FD(fd), &r.seen_info) != .OK || !ees_remote_seen_current(host, reader) do return false
	if reader.store.data == nil && !ees_remote_seen_empty(fd) do return false
	// Validate the entire referenced chain without keeping historical payloads
	// or receipts in memory. Last-published index data may be one head ahead.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return false
	defer virtual.arena_destroy(&scratch)
	key, hash: [64]u8
	has_previous := cp.seen_key != ""
	copy(key[:], cp.seen_key)
	copy(hash[:], cp.seen_chain)
	remaining := cp.seen_count
	last_batch := cp.remote_candidate.batch if cp.batch != "" else cp.remote_position.batch
	for remaining > 0 {
		if !has_previous do return false
		virtual.arena_free_all(&scratch)
		temp := virtual.arena_allocator(&scratch)
		entry, status := ees_remote_seen_read(reader, string(key[:]), temp)
		if status != .Ok || entry.records <= 0 || entry.records > remaining || entry.hash != string(hash[:]) ||
		   entry.batch > last_batch || !ees_remote_seen_remember(r, string(key[:]), string(hash[:]), host.allocator) {
			return false
		}
		remaining -= entry.records
		last_batch = entry.batch
		has_previous = entry.previous != ""
		copy(key[:], entry.previous)
		copy(hash[:], entry.previous_hash)
	}
	return !has_previous
}

@(private = "file")
ees_remote_seen_empty :: proc(dir: i32) -> bool {
	copy_fd := posix.dup(posix.FD(dir))
	if copy_fd < 0 do return false
	stream := posix.fdopendir(copy_fd)
	if stream == nil {
		_ = posix.close(copy_fd)
		return false
	}
	valid := true
	for {
		posix.set_errno(posix.Errno(0))
		entry := posix.readdir(stream)
		if entry == nil {
			valid = posix.errno() == posix.Errno(0)
			break
		}
		name := string(cstring(&entry.d_name[0]))
		if name != "." && name != ".." {
			valid = false
			break
		}
	}
	return posix.closedir(stream) == .OK && valid
}

@(private)
ees_remote_event_key :: proc(reader: ^Ees_Reader, id: string) -> [64]u8 {
	return evs.digest_text(evs.digest_fields({"noko.events.source.seen.v1", string(reader.store.binding[:]), id}))
}

// The file is the durable index. This cache records membership in the
// checkpoint's authenticated chain plus the owner's just-published witness.
@(private = "file")
ees_remote_seen_remember :: proc(r: ^Ees_Remote_Reader, key, value: string, a: mem.Allocator) -> bool {
	k := ees_remote_decode_digest(key) or_return
	v := ees_remote_decode_digest(value) or_return
	if r.seen == nil {
		r.seen = make(map[evs.Digest]evs.Digest, a)
	}
	if k in r.seen do return false
	_, err := map_insert(&r.seen, k, v)
	return err == nil
}

@(private = "file")
ees_remote_seen_read :: proc(reader: ^Ees_Reader, key: string, a: mem.Allocator) -> (record: Ees_Remote_Seen, found: Ees_Found = .Unsafe) {
	if !evs.remote_digest_string(key) do return
	name: [65]u8
	copy(name[:], key)
	dir := reader.remote.seen_dir
	fd := i32(posix.openat(posix.FD(dir), cstring(&name[0]), EES_SOURCE_FLAGS, {}))
	if fd < 0 {
		return {}, .Absent if posix.errno() == .ENOENT else .Unsafe
	}
	if !ees_remote_no_acl(fd) {
		_ = posix.close(posix.FD(fd))
		return
	}
	data, stable := ees_read_stable_config(dir, fd, cstring(&name[0]), EES_REMOTE_WITNESS_MAX, a)
	if !stable do return
	r, valid := ees_remote_seen_decode(reader, key, data, a)
	return r, .Ok if valid else .Unsafe
}

@(private = "file")
ees_remote_seen_decode :: proc(reader: ^Ees_Reader, key: string, data: []u8, a: mem.Allocator) -> (record: Ees_Remote_Seen, ok: bool) {
	if len(data) < 66 || data[64] != '\n' do return
	hash := evs.digest_text(evs.digest_bytes(data[65:]))
	if string(hash[:]) != string(data[:64]) do return
	d := evs.parse(data[65:], a, evs.MAX_CONFIG_DEPTH) or_return
	witnesses := evs.member_of_kind(&d, 0, "witnesses", .Array) or_return
	batch := evs.member_of_kind(&d, 0, "batch", .Number) or_return
	version := evs.member_of_kind(&d, 0, "version", .Number) or_return
	previous := evs.member_of_kind(&d, 0, "previous", .String) or_return
	previous_hash := evs.member_of_kind(&d, 0, "previous_hash", .String) or_return
	event_id := evs.source_text(&d, 0, "event")
	expected := ees_remote_event_key(reader, event_id)
	binding := evs.digest_text(reader.store.binding)
	r := Ees_Remote_Seen{
		hash = string(data[:64]), previous = d.nodes[previous].text, previous_hash = d.nodes[previous_hash].text,
		semantic = evs.source_text(&d, 0, "semantic"), log_generation = evs.source_text(&d, 0, "log_generation"),
		pins = evs.source_text(&d, 0, "pins"), records = d.nodes[witnesses].count,
		witnesses = witnesses, doc = d,
	}
	r.batch = evs.parse_integer(d.nodes[batch].text) or_return
	if d.nodes[0].count != 10 || d.nodes[version].text != "1" || event_id == "" || string(expected[:]) != key ||
	   evs.source_text(&d, 0, "binding") != string(binding[:]) || r.batch < 1 || r.records == 0 ||
	   !evs.remote_digest_string(r.semantic) || !evs.remote_digest_string(r.log_generation) ||
	   !evs.remote_digest_string(r.pins) || (r.previous == "") != (r.previous_hash == "") ||
	   (r.previous != "" && !(evs.remote_digest_string(r.previous) && evs.remote_digest_string(r.previous_hash))) {
		return
	}
	for row := d.nodes[witnesses].first; row != 0; row = d.nodes[row].sibling {
		if d.nodes[row].kind != .Array || d.nodes[row].count != 4 do return
		rule := evs.element(&d, row, 0) or_return
		id := evs.element(&d, row, 1) or_return
		line := evs.element(&d, row, 2) or_return
		detail := evs.element(&d, row, 3) or_return
		if d.nodes[rule].kind != .String || d.nodes[id].kind != .String || d.nodes[line].kind != .String ||
		   d.nodes[detail].kind != .String || !evs.remote_digest_string(d.nodes[line].text) {
			return
		}
		expected_id := evs.receipt_id(reader.binding.id, event_id, d.nodes[rule].text)
		if d.nodes[id].text != string(expected_id[:]) do return
	}
	return r, true
}

@(private = "file")
ees_remote_seen_lookup :: proc(reader: ^Ees_Reader, event_id: string, a: mem.Allocator) -> (Ees_Remote_Seen, bool, bool) {
	key := ees_remote_event_key(reader, event_id)
	hash_key := evs.digest_fields({"noko.events.source.seen.v1", string(reader.store.binding[:]), event_id})
	hash, indexed := reader.remote.seen[hash_key]
	entry, found := ees_remote_seen_read(reader, string(key[:]), a)
	if found == .Absent do return {}, false, !indexed
	if found != .Ok do return {}, false, false
	if indexed {
		text := evs.digest_text(hash)
		if entry.hash != string(text[:]) do return {}, false, false
	}
	return entry, indexed, true
}

ees_remote_seen_before_head :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint,
	e: evs.Envelope, a: mem.Allocator) -> (bool, bool) {
	if !ees_remote_seen_current(host, reader) do return false, false
	entry, indexed, valid := ees_remote_seen_lookup(reader, e.event_id, a)
	if !valid do return false, false
	if entry.hash == "" do return false, true
	if entry.semantic != cp.semantics[cp.head] do return false, false
	if indexed {
		return true, !cp.armed && cp.marker == ""
	}
	// A crash after index sync, before the checkpoint advance may leave one
	// orphan. Its exact log witness is rechecked while holding the log lock.
	return false, cp.armed && entry.batch == cp.remote_candidate.batch &&
		entry.log_generation == cp.log_generation && entry.previous == cp.seen_key &&
		entry.previous_hash == cp.seen_chain
}

@(private = "file")
ees_remote_log_id :: proc(log: ^Ees_Log, a: mem.Allocator) -> (string, bool) {
	if log.fd < 0 do return "", true
	w := evs.writer(a, 96)
	evs.put_integer(&w, i64(log.snapshot.st_dev))
	evs.put(&w, ":")
	evs.put_integer(&w, i64(log.snapshot.st_ino))
	evs.put(&w, ":")
	evs.put_integer(&w, i64(log.snapshot.st_birthtimespec.tv_sec))
	evs.put(&w, ":")
	evs.put_integer(&w, i64(log.snapshot.st_birthtimespec.tv_nsec))
	if w.failed do return "", false
	hash := evs.digest_text(evs.digest_bytes(w.bytes[:]))
	text, err := clone_remote_hash(&hash, a)
	return text, err
}

clone_remote_hash :: proc(hash: ^[64]u8, a: mem.Allocator) -> (string, bool) {
	buf, err := make([]u8, len(hash), a)
	if err != nil do return "", false
	copy(buf, hash[:])
	return string(buf), true
}

@(private = "file")
ees_remote_matching :: proc(config: ^Ees_Config, id: string) -> int {
	n := 0
	for rule in config.rules {
		if rule.source == id do n += 1
	}
	return n
}

ees_remote_preflight :: proc(run: ^Ees_Run, log: ^Ees_Log, e: evs.Envelope, a: mem.Allocator) -> Ees_Done {
	offer := run.source_offer
	reader, cp := offer.reader, offer.cp
	generation, valid := ees_remote_log_id(log, a)
	if !valid || generation == "" do return .Log_Failed
	if cp.armed {
		return .Ok if cp.log_generation == generation else .Unrecorded
	}
	n := ees_remote_matching(run.config, e.source_id)
	if n > EES_REMOTE_SEEN_MAX - cp.seen_count do return .Full
	for key in log.keys {
		if key.source == e.source_id && key.event == e.event_id do return .Log_Failed
	}
	if !ees_log_sync(log) || !rd_sync(run.config.root_fd) do return .Uncertain
	if !ees_remote_controls_current(offer.host, reader, a) do return .Stopped
	cp.armed, cp.log_generation = true, generation
	return .Ok if ees_source_save(offer.host, reader, cp^, a, .Arm) else .Uncertain
}

ees_remote_check_page_log :: proc(server: ^Ees_Server, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator,
	all_indexed: ^bool = nil) -> Ees_Done {
	guard: Ees_Guard
	_ = ees_guard_init(&guard, a)
	log: Ees_Log
	defer ees_log_close(&log)
	root := server.run.config.root_fd
	opened := ees_log_open(&log, root, false, .Serve, &server.run.agents, &guard, try_once = true)
	if opened != .Ok do return opened
	generation, valid := ees_remote_log_id(&log, a)
	if !valid || (cp.armed && cp.log_generation != generation) do return .Unrecorded
	new_ids: [1000]string
	new_count := 0
	rules := ees_remote_matching(server.run.config, reader.binding.id)
	for text, i in cp.events {
		if i < cp.head do continue
		doc, parsed := evs.parse(transmute([]u8)text, a, evs.MAX_CONFIG_DEPTH-1)
		if !parsed do return .Log_Failed
		e, shaped := evs.envelope_full(&doc)
		if !shaped do return .Log_Failed
		entry, indexed, ready := ees_remote_seen_lookup(reader, e.event_id, a)
		if !ready || (entry.hash != "" && entry.semantic != cp.semantics[i]) do return .Log_Failed
		armed := cp.armed && i == cp.head
		if entry.hash != "" && !indexed && !armed do return .Unrecorded
		if indexed && !ees_remote_seen_rules(server.run.config, reader.binding.id, &entry) do return .Log_Failed
		if indexed && reader.remote.descriptor.operation == .Relay_Verify &&
		   (log.needs_lf || entry.log_generation != generation || !ees_remote_seen_receipts(&entry, &log, e)) {
			return .Unrecorded
		}
		if !indexed {
			fresh := true
			for id in new_ids[:new_count] {
				if id == e.event_id {
					fresh = false
					break
				}
			}
			if fresh {
				if new_count == len(new_ids) do return .Log_Failed
				new_ids[new_count] = e.event_id
				new_count += 1
			}
		}
		for key, j in log.keys {
			if key.source != e.source_id || key.event != e.event_id do continue
			if !armed && !indexed do return .Log_Failed
			r := log.receipts[log.physical[j]]
			if indexed && !ees_remote_seen_matches(&entry, r) do return .Log_Failed
			old, saved := evs.parse(transmute([]u8)r.envelope, a, evs.MAX_CONFIG_DEPTH-1)
			if !saved do return .Log_Failed
			old_e, complete := evs.envelope_full(&old)
			if !complete || !evs.source_same_content(&doc, &old, e, old_e, reader.binding.adapter == .Matrix, a) {
				return .Log_Failed
			}
		}
	}
	if rules <= 0 || new_count > (EES_REMOTE_SEEN_MAX - cp.seen_count) / rules do return .Full
	if !ees_log_close(&log) do return .Uncertain
	if all_indexed != nil do all_indexed^ = new_count == 0
	return .Ok
}

@(private = "file")
ees_remote_seen_receipts :: proc(entry: ^Ees_Remote_Seen, log: ^Ees_Log, event: evs.Envelope) -> bool {
	d := &entry.doc
	for row := d.nodes[entry.witnesses].first; row != 0; row = d.nodes[row].sibling {
		rule := evs.element(d, row, 0) or_return
		found := evs.match_and_deduplicate(log.keys[:], {event.source_id, event.event_id, d.nodes[rule].text}, .Serve, false)
		if found.step != .Duplicate do return false
	}
	return true
}

@(private = "file")
ees_remote_seen_rules :: proc(config: ^Ees_Config, source: string, entry: ^Ees_Remote_Seen) -> bool {
	d := &entry.doc
	row := d.nodes[entry.witnesses].first
	for rule in config.rules {
		if rule.source != source do continue
		if row == 0 do return false
		id := evs.element(d, row, 0) or_return
		if d.nodes[id].text != rule.id do return false
		row = d.nodes[row].sibling
	}
	return row == 0
}

@(private = "file")
ees_remote_seen_matches :: proc(entry: ^Ees_Remote_Seen, receipt: evs.Receipt) -> bool {
	d := &entry.doc
	digest := evs.digest_text(receipt.line_digest)
	for at := d.nodes[entry.witnesses].first; at != 0; at = d.nodes[at].sibling {
		rule := evs.element(d, at, 0) or_return
		if d.nodes[rule].text != receipt.rule_id do continue
		id := evs.element(d, at, 1) or_return
		line := evs.element(d, at, 2) or_return
		detail := evs.element(d, at, 3) or_return
		return d.nodes[id].text == receipt.receipt_id && d.nodes[line].text == string(digest[:]) &&
			d.nodes[detail].text == receipt.detail
	}
	return false
}

ees_remote_witness :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint,
	e: evs.Envelope, items: []Ees_Item, a: mem.Allocator) -> Ees_Done {
	if !cp.armed || cp.marker != "" || cp.head < 0 || cp.head >= len(cp.events) || len(cp.semantics) != len(cp.events) ||
	   len(items) == 0 || len(items) != ees_remote_matching(host.config, e.source_id) ||
	   len(items) > EES_REMOTE_SEEN_MAX - cp.seen_count || !ees_remote_seen_current(host, reader) {
		return .Uncertain
	}
	doc, parsed := evs.parse(transmute([]u8)cp.events[cp.head], a, evs.MAX_CONFIG_DEPTH-1)
	if !parsed do return .Uncertain
	head, valid_head := evs.envelope_full(&doc)
	if !valid_head || head.source_id != e.source_id || head.event_id != e.event_id || head.occurred_at != e.occurred_at {
		return .Uncertain
	}
	guard: Ees_Guard
	_ = ees_guard_init(&guard, a)
	log: Ees_Log
	defer ees_log_close(&log)
	root := host.config.root_fd
	opened := ees_log_open(&log, root, true, .Serve, nil, &guard, existing_only = true, try_once = true)
	if opened != .Ok do return opened
	if reader.remote.descriptor.operation == .Relay_Verify && log.needs_lf do return .Unrecorded
	generation, valid_log := ees_remote_log_id(&log, a)
	if !valid_log do return .Uncertain
	if cp.log_generation != generation || !ees_log_sync(&log) || !rd_sync(root) do return .Uncertain
	w := evs.writer(a, EES_REMOTE_WITNESS_MAX)
	evs.put(&w, "0000000000000000000000000000000000000000000000000000000000000000\n")
	evs.put(&w, `{"version":1,"batch":`)
	evs.put_integer(&w, cp.remote_candidate.batch)
	binding := evs.digest_text(reader.store.binding)
	pins := evs.digest_text(evs.digest_fields({cp.pins}))
	for f in ([7][2]string{
		{"binding", string(binding[:])}, {"event", e.event_id}, {"semantic", cp.semantics[cp.head]},
		{"previous", cp.seen_key}, {"previous_hash", cp.seen_chain}, {"log_generation", generation},
		{"pins", string(pins[:])},
	}) {
		evs.put(&w, ",")
		evs.put_quoted(&w, f[0])
		evs.put(&w, ":")
		evs.put_quoted(&w, f[1])
	}
	evs.put(&w, `,"witnesses":[`)
	i := 0
	for rule in host.config.rules {
		if rule.source != e.source_id do continue
		item := items[i]
		key := evs.receipt_key(item.receipt)
		if key != (evs.Key{e.source_id, e.event_id, rule.id}) do return .Uncertain
		found := evs.match_and_deduplicate(log.keys[:], key, .Serve, false)
		if found.step != .Duplicate do return .Uncertain
		saved := log.receipts[log.physical[found.existing]]
		if saved.receipt_id != item.receipt.receipt_id || saved.detail != item.receipt.detail do return .Uncertain
		prior, valid := evs.parse(transmute([]u8)saved.envelope, a, evs.MAX_CONFIG_DEPTH-1)
		if !valid do return .Uncertain
		prior_head, complete := evs.envelope_full(&prior)
		if !complete || !evs.source_same_content(&doc, &prior, head, prior_head, reader.binding.adapter == .Matrix, a) do return .Uncertain
		if i != 0 do evs.put(&w, ",")
		evs.put(&w, "[")
		evs.put_quoted(&w, saved.rule_id)
		evs.put(&w, ",")
		evs.put_quoted(&w, saved.receipt_id)
		evs.put(&w, ",")
		exact := evs.digest_text(saved.line_digest)
		evs.put_quoted(&w, string(exact[:]))
		evs.put(&w, ",")
		evs.put_quoted(&w, saved.detail)
		evs.put(&w, "]")
		i += 1
	}
	evs.put(&w, "]}")
	if w.failed || !ees_remote_recheck(host, reader, a) || !ees_log_close(&log) do return .Uncertain
	hash := evs.digest_text(evs.digest_bytes(w.bytes[65:]))
	copy(w.bytes[:64], hash[:])
	key := ees_remote_event_key(reader, e.event_id)
	prev, indexed, valid := ees_remote_seen_lookup(reader, e.event_id, a)
	if !valid || indexed do return .Uncertain
	if prev.hash != "" && prev.hash != string(hash[:]) do return .Uncertain
	durable: bool
	if prev.hash == "" {
		name: [65]u8
		copy(name[:], key[:])
		info: posix.stat_t
		durable = ees_state_publish(reader.remote.seen_dir, cstring(&name[0]), w.bytes[:], &info,
			.Seen_Leaf, &reader.store.test_publication)
	} else {
		durable = !ees_publication_cut(&reader.store.test_publication, .Seen_Resync, string(key[:]), .New) &&
			rd_sync(reader.remote.seen_dir)
	}
	if !durable {
		ees_source_publication_failed(reader)
		return .Uncertain
	}
	chain, chain_ok := clone_remote_hash(&hash, a)
	key_text, key_ok := clone_remote_hash(&key, a)
	if !chain_ok || !key_ok do return .Uncertain
	if !ees_remote_seen_remember(&reader.remote, key_text, chain, host.allocator) do return .Uncertain
	cp.seen_chain, cp.seen_key = chain, key_text
	cp.seen_count += len(items)
	cp.log_generation = ""
	return .Ok
}

ees_remote_all_seen :: proc(reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> bool {
	for text, i in cp.events {
		doc := evs.parse(transmute([]u8)text, a, evs.MAX_CONFIG_DEPTH-1) or_return
		e := evs.envelope_full(&doc) or_return
		entry, indexed, ready := ees_remote_seen_lookup(reader, e.event_id, a)
		if !ready || !indexed || entry.semantic != cp.semantics[i] do return false
	}
	return true
}
