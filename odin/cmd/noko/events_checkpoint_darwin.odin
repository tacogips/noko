#+build darwin
package main

import "core:crypto"
import "core:mem"
import "core:mem/virtual"
import "core:sys/posix"
import "core:time"
import evs "../../eventsserve"
import tr "../../connectors/transport"

EES_SOURCE_STATE_MAX :: 24 * 1024 * 1024
EES_SOURCE_BYTES_MAX :: 96 * 1024 * 1024

Ees_Position :: struct {
	offset, generation: i64,
	token, prefix, inventory: string,
}

Ees_Checkpoint :: struct {
	position, candidate: Ees_Position,
	events: [dynamic]string,
	head: int,
	batch, marker, rules: string,
	remote_position, remote_candidate: evs.Remote_Position,
	generation, attempt: i64,
	credentials, pins, seen_chain, seen_key, log_generation: string,
	seen_count: int,
	armed, baseline_issued: bool,
	routes: []evs.Remote_Route,
	semantics: []string,
}

Ees_Source_Store :: struct {
	lock: i32,
	lock_info, state_info: posix.stat_t,
	dir: i32, // borrowed from the host
	key: [65]u8,
	lock_name: [70]u8,
	data: []u8, // exact owned allocation
	binding: evs.Digest,
	remote: bool,
	operation: evs.Remote_Operation,
	publication_failed: bool, // old cache is unusable until the store is reopened
	test_publication: Ees_Publication_Test,
}

Ees_Relay_Options :: struct {
	descriptor: evs.Remote_Descriptor,
	binding: evs.Digest, // full owner/checkpoint binding
	instance: string, // registered instance, chosen by the owner
	base_fd: i32, // borrowed verified BASE
	store: ^Ees_Source_Store, // borrowed locked source slot, stable through close
	existing_position: bool, // a checkpoint (pending or settled) already exists
	test: ^tr.Test_Setup, // consulted only in test builds
	test_deadline: ^bool, // borrowed through close and read between exchanges
	test_seconds: ^i64, // borrowed through close and set between synchronous calls
}

Ees_Publication_Op :: enum u8 { Checkpoint, Arm, Candidate, Seen_Leaf, Seen_Resync, Seen_Index, Promotion }
Ees_Publication_Cut :: enum u8 { None, Old, New }

when ODIN_TEST {
	Ees_Publication_Test :: struct {
		op: Ees_Publication_Op,
		key: [64]u8,
		cut: Ees_Publication_Cut,
		hits: int,
	}
} else {
	Ees_Publication_Test :: struct {}
}

ees_publication_cut :: proc(fault: ^Ees_Publication_Test, op: Ees_Publication_Op, key: string, cut: Ees_Publication_Cut) -> bool {
	when ODIN_TEST {
		if fault != nil && fault.hits == 0 && fault.op == op && string(fault.key[:]) == key && fault.cut == cut {
			fault.hits += 1
			return true
		}
	}
	return false
}

@(private = "file")
ees_position_write :: proc(w: ^evs.Writer, p: Ees_Position) {
	evs.put(w, `{"offset":`)
	evs.put_integer(w, p.offset)
	evs.put(w, `,"generation":`)
	evs.put_integer(w, p.generation)
	evs.put(w, `,"token":`)
	evs.put_quoted(w, p.token)
	evs.put(w, `,"prefix":`)
	evs.put_quoted(w, p.prefix)
	evs.put(w, `,"inventory":`)
	evs.put_quoted(w, p.inventory)
	evs.put(w, "}")
}

@(private = "file")
ees_position_read :: proc(d: ^evs.Doc, at: int) -> (p: Ees_Position, ok: bool) {
	if d.nodes[at].count != 5 do return
	offset := evs.member_of_kind(d, at, "offset", .Number) or_return
	generation := evs.member_of_kind(d, at, "generation", .Number) or_return
	token := evs.member_of_kind(d, at, "token", .String) or_return
	prefix := evs.member_of_kind(d, at, "prefix", .String) or_return
	inventory := evs.member_of_kind(d, at, "inventory", .String) or_return
	p.offset = evs.parse_integer(d.nodes[offset].text) or_return
	p.generation = evs.parse_integer(d.nodes[generation].text) or_return
	p.token, p.prefix, p.inventory = d.nodes[token].text, d.nodes[prefix].text, d.nodes[inventory].text
	if p.offset < 0 || p.generation < 0 || len(p.token) > evs.MAX_SOURCE_TOKEN ||
	   len(p.prefix) != (64 if p.offset > 0 else 0) {
	   return
	}
	return p, true
}

// A new state has no committed observations. The checksum covers the exact
// bytes following it; version and binding are checked before recovery.
ees_checkpoint :: proc(s: ^Ees_Source_Store, a: mem.Allocator) -> (cp: Ees_Checkpoint, ok: bool) {
	if s.publication_failed do return {}, false
	if s.data == nil do return {}, true
	if len(s.data) <= 65 || s.data[64] != '\n' do return
	body := s.data[65:]
	checksum := evs.digest_text(evs.digest_bytes(body))
	if string(s.data[:64]) != string(checksum[:]) do return
	d := evs.parse(body, a, evs.MAX_CONFIG_DEPTH) or_return
	if d.nodes[0].kind != .Object || d.nodes[0].count != (20 if s.remote else 9) do return
	version := evs.member_of_kind(&d, 0, "version", .Number) or_return
	key := evs.digest_text(s.binding)
	if d.nodes[version].text != ("2" if s.remote else "1") || evs.source_text(&d, 0, "binding") != string(key[:]) do return
	position := evs.member_of_kind(&d, 0, "position", .Object) or_return
	candidate := evs.member_of_kind(&d, 0, "candidate", .Object) or_return
	if s.remote {
		cp.remote_position = ees_remote_position_read(&d, position) or_return
		cp.remote_candidate = ees_remote_position_read(&d, candidate) or_return
		if !ees_checkpoint_remote_header(s, &d, &cp) do return
	} else {
		cp.position = ees_position_read(&d, position) or_return
		cp.candidate = ees_position_read(&d, candidate) or_return
	}
	batch := evs.member_of_kind(&d, 0, "batch", .String) or_return
	marker := evs.member_of_kind(&d, 0, "marker", .String) or_return
	rules := evs.member_of_kind(&d, 0, "rules", .String) or_return
	cp.batch, cp.marker, cp.rules = d.nodes[batch].text, d.nodes[marker].text, d.nodes[rules].text
	events := evs.member_of_kind(&d, 0, "events", .Array) or_return
	head := evs.member_of_kind(&d, 0, "head", .Number) or_return
	index := evs.parse_integer(d.nodes[head].text) or_return
	count := d.nodes[events].count
	if index < 0 || index > i64(count) || (cp.marker != "" && index == i64(count)) do return
	if cp.batch == "" && (cp.candidate != {} || cp.remote_candidate != {} || count != 0 || cp.marker != "" ||
	   cp.rules != "" || cp.armed || cp.log_generation != "" || cp.pins != "" || cp.generation != 0 || cp.attempt != 0) {
		return
	}
	if s.remote && cp.batch != "" && (cp.generation < 1 || cp.attempt < 1 || cp.pins == "" ||
	   cp.armed != (cp.log_generation != "") || cp.armed && index == i64(count)) {
		return
	}
	if cp.batch != "" && (len(cp.batch) != 64 || cp.rules == "") do return
	cp.head = int(index)
	cp.events = make([dynamic]string, a)
	if reserve(&cp.events, count) != nil do return
	if s.remote {
		routes, route_err := make([]evs.Remote_Route, count, a)
		semantics, semantic_err := make([]string, count, a)
		if route_err != nil || semantic_err != nil do return
		cp.routes, cp.semantics = routes, semantics
	}
	for i := d.nodes[events].first; i != 0; i = d.nodes[i].sibling {
		if s.remote {
			at := len(cp.events)
			if d.nodes[i].kind != .Object || d.nodes[i].count != 4 do return
			channel := evs.member_of_kind(&d, i, "channel", .String) or_return
			id := evs.member_of_kind(&d, i, "message", .String) or_return
			semantic := evs.source_text(&d, i, "semantic")
			if !evs.remote_digest_string(semantic) do return
			cp.routes[at], cp.semantics[at] = {d.nodes[channel].text, d.nodes[id].text}, semantic
			envelope := evs.source_text(&d, i, "envelope")
			if envelope == "" || len(envelope) > evs.MAX_ENVELOPE_BYTES do return
			append(&cp.events, envelope)
			continue
		}
		if d.nodes[i].kind != .String || len(d.nodes[i].text) > evs.MAX_ENVELOPE_BYTES do return
		append(&cp.events, d.nodes[i].text)
	}
	return cp, true
}

@(private = "file")
ees_checkpoint_wire :: proc(s: ^Ees_Source_Store, cp: Ees_Checkpoint, a: mem.Allocator) -> (wire: []u8, ok: bool) {
	w := evs.writer(a, EES_SOURCE_STATE_MAX)
	evs.put(&w, "0000000000000000000000000000000000000000000000000000000000000000\n")
	evs.put(&w, `{"version":2,"binding":` if s.remote else `{"version":1,"binding":`)
	key := evs.digest_text(s.binding)
	evs.put_quoted(&w, string(key[:]))
	evs.put(&w, `,"position":`)
	if s.remote {
		ees_remote_position_write(&w, cp.remote_position)
		evs.put(&w, `,"candidate":`)
		ees_remote_position_write(&w, cp.remote_candidate)
		ees_checkpoint_remote_fields(&w, s.operation, cp)
		if len(cp.routes) != len(cp.events) || len(cp.semantics) != len(cp.events) do return
	} else {
		ees_position_write(&w, cp.position)
		evs.put(&w, `,"candidate":`)
		ees_position_write(&w, cp.candidate)
	}
	evs.put(&w, `,"head":`)
	evs.put_integer(&w, i64(cp.head))
	evs.put(&w, `,"batch":`)
	evs.put_quoted(&w, cp.batch)
	evs.put(&w, `,"marker":`)
	evs.put_quoted(&w, cp.marker)
	evs.put(&w, `,"rules":`)
	evs.put_quoted(&w, cp.rules)
	evs.put(&w, `,"events":[`)
	for event, i in cp.events {
		if i != 0 do evs.put(&w, ",")
		if s.remote {
			evs.put(&w, `{"channel":`)
			evs.put_quoted(&w, cp.routes[i].channel)
			evs.put(&w, `,"message":`)
			evs.put_quoted(&w, cp.routes[i].message_id)
			evs.put(&w, `,"semantic":`)
			evs.put_quoted(&w, cp.semantics[i])
			evs.put(&w, `,"envelope":`)
		}
		evs.put_quoted(&w, event)
		if s.remote do evs.put(&w, "}")
	}
	evs.put(&w, "]}")
	if w.failed do return
	hash := evs.digest_text(evs.digest_bytes(w.bytes[65:]))
	copy(w.bytes[:64], hash[:])
	return w.bytes[:], true
}

ees_checkpoint_current :: proc(store: ^Ees_Source_Store) -> bool {
	if store.publication_failed do return false
	if store.lock < 0 do return true
	if !ees_file_stable(store.dir, cstring(&store.lock_name[0]), store.lock, store.lock_info) do return false
	state: posix.stat_t
	result := posix.fstatat(posix.FD(store.dir), cstring(&store.key[0]), &state, {.SYMLINK_NOFOLLOW})
	if store.data == nil do return result != .OK && posix.errno() == .ENOENT
	return result == .OK && rd_same_snapshot(state, store.state_info) &&
		(!store.remote || ees_remote_private_named(store.dir, cstring(&store.key[0])))
}

// Read independently of the owner's cached page. The decoded result borrows
// the caller's arena. A changed snapshot cannot supply authority to this owner.
ees_checkpoint_disk :: proc(store: ^Ees_Source_Store, a: mem.Allocator) -> (cp: Ees_Checkpoint, ok: bool) {
	if store.lock < 0 || !ees_checkpoint_current(store) do return {}, false
	if store.data == nil do return {}, true
	name := cstring(&store.key[0])
	fd := i32(posix.openat(posix.FD(store.dir), name, EES_SOURCE_FLAGS, {}))
	wire := ees_read_stable_config(store.dir, fd, name, EES_SOURCE_STATE_MAX, a) or_return
	if string(wire) != string(store.data) || !ees_checkpoint_current(store) do return {}, false
	snapshot := Ees_Source_Store{data = wire, binding = store.binding, remote = store.remote, operation = store.operation}
	return ees_checkpoint(&snapshot, a)
}

ees_checkpoint_save :: proc(host: ^Ees_Sources, store: ^Ees_Source_Store, cp: Ees_Checkpoint, a: mem.Allocator,
	op: Ees_Publication_Op = .Checkpoint) -> bool {
	if store.publication_failed do return false
	wire := ees_checkpoint_wire(store, cp, a) or_return
	if len(wire) > EES_SOURCE_BYTES_MAX - (host.bytes - len(store.data)) do return false
	saved, err := make([]u8, len(wire), host.allocator)
	if err != nil do return false
	published := false
	defer if !published do delete(saved, host.allocator)
	copy(saved, wire)
	if !host.read_only {
		if !ees_checkpoint_current(store) do return false
		info: posix.stat_t
		if !ees_state_publish(store.dir, cstring(&store.key[0]), saved, &info, op, &store.test_publication) {
			store.publication_failed = true
			return false
		}
		store.state_info = info
	}
	host.bytes += len(saved) - len(store.data)
	delete(store.data, host.allocator)
	store.data = saved
	published = true
	return true
}

// Caller holds the source reservation. The named generation is checked and
// the containing directory is synced before the owner can use the new state.
ees_state_publish :: proc(dir_fd: i32, key: cstring, data: []u8, info: ^posix.stat_t,
	op: Ees_Publication_Op = .Checkpoint, fault: ^Ees_Publication_Test = nil) -> bool {
	random: [16]u8
	crypto.rand_bytes(random[:])
	digest := evs.digest_text(evs.digest_bytes(random[:]))
	name: [70]u8
	copy(name[:], ".tmp-")
	copy(name[5:], digest[:])
	tmp := cstring(&name[0])
	dir := posix.FD(dir_fd)
	fd := posix.openat(dir, tmp, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {.IRUSR, .IWUSR})
	if fd < 0 do return false
	written := rd_write(i32(fd), data) && rd_sync(i32(fd))
	closed := posix.close(fd) == .OK
	if !written || !closed || ees_publication_cut(fault, op, string(key), .Old) || posix.renameat(dir, tmp, dir, key) != .OK {
		_ = posix.unlinkat(dir, tmp, {})
		return false
	}
	if ees_publication_cut(fault, op, string(key), .New) do return false
	return posix.fstatat(dir, key, info, {.SYMLINK_NOFOLLOW}) == .OK && rd_sync(dir_fd)
}

ees_checkpoint_open :: proc(host: ^Ees_Sources, source: ^Ees_Reader, a: mem.Allocator) -> bool {
	store := &source.store
	store.dir, store.lock = host.dir, -1
	key := evs.digest_text(evs.digest_fields({source.binding.id}))
	copy(store.key[:], key[:])
	copy(store.lock_name[:], key[:])
	copy(store.lock_name[64:], ".lock")
	if host.dir < 0 do return true
	dir := posix.FD(host.dir)
	if !host.read_only {
		store.lock = i32(posix.openat(dir, cstring(&store.lock_name[0]),
			{.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {.IRUSR, .IWUSR}))
		if store.lock < 0 || !ees_source_lock(store.lock) ||
		   posix.fstat(posix.FD(store.lock), &store.lock_info) != .OK || !ees_file_stable(store.dir, cstring(&store.lock_name[0]), store.lock, store.lock_info) {
		   return false
		}
	}
	name := cstring(&store.key[0])
	fd := i32(posix.openat(dir, name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}, {}))
	if fd < 0 {
		if posix.errno() != .ENOENT do return false
		store.publication_failed = false
		return true
	}
	if posix.fstat(posix.FD(fd), &store.state_info) != .OK || (store.remote && !ees_remote_no_acl(fd)) {
		_ = posix.close(posix.FD(fd))
		return false
	}
	wire := ees_read_stable_config(store.dir, fd, name, EES_SOURCE_STATE_MAX, a) or_return
	named: posix.stat_t
	if posix.fstatat(dir, name, &named, {.SYMLINK_NOFOLLOW}) != .OK || !rd_same_snapshot(named, store.state_info) do return false
	if len(wire) == 0 || len(wire) > EES_SOURCE_BYTES_MAX - host.bytes do return false
	data, err := make([]u8, len(wire), host.allocator)
	if err != nil do return false
	copy(data, wire)
	store.data = data
	host.bytes += len(wire)
	store.publication_failed = false
	_, valid := ees_checkpoint(store, a)
	store.publication_failed = !valid
	return valid
}

foreign import source_lib "system:c"
foreign source_lib {
	@(private, link_name = "flock")
	ees_source_flock :: proc "c" (fd: i32, op: i32) -> i32 ---
}

ees_source_lock :: proc(fd: i32, mode: i32 = 2 | 4) -> bool {
	for {
		if ees_source_flock(fd, mode) == 0 do return true
		if posix.errno() != .EINTR do return false
	}
}

// Validate the representation of this adapter's committed and pending
// positions before doing any I/O based on the recovered values.
ees_checkpoint_shape :: proc(reader: ^Ees_Reader, cp: ^Ees_Checkpoint) -> bool {
	if reader.mode == .Remote {
		op := reader.remote.descriptor.operation
		if !evs.remote_position_valid(op, cp.remote_position, reader.binding.id) do return false
		if cp.batch == "" do return true
		return evs.remote_advances(op, cp.remote_position, cp.remote_candidate, reader.binding.id)
	}
	if !ees_checkpoint_position_valid(reader.binding.adapter, cp.position) do return false
	if cp.batch == "" do return true
	if !ees_checkpoint_position_valid(reader.binding.adapter, cp.candidate) do return false
	if reader.binding.adapter == .File_Change {
		return cp.candidate.generation > cp.position.generation &&
			cp.candidate.generation - cp.position.generation == 1
	}
	return cp.candidate.offset > cp.position.offset &&
		(reader.binding.adapter == .Webhooky || cp.candidate.token != cp.position.token)
}

@(private = "file")
ees_checkpoint_position_valid :: proc(adapter: evs.Source_Adapter, p: Ees_Position) -> bool {
	if adapter == .File_Change {
		return p.offset == 0 && p.token == "" && p.prefix == "" &&
			(p.inventory != "") == (p.generation > 0)
	}
	if p.generation != 0 || p.inventory != "" do return false
	if (adapter == .Webhooky || p.offset == 0) != (p.token == "") do return false
	for byte in transmute([]u8)p.prefix {
		if !(byte >= '0' && byte <= '9') && !(byte >= 'a' && byte <= 'f') do return false
	}
	return true
}


@(private = "file")
ees_remote_position_write :: proc(w: ^evs.Writer, p: evs.Remote_Position) {
	evs.put(w, `{"batch":`)
	evs.put_integer(w, p.batch)
	evs.put(w, `,"token":`)
	evs.put_quoted(w, p.token)
	evs.put(w, "}")
}

@(private = "file")
ees_remote_position_read :: proc(d: ^evs.Doc, at: int) -> (p: evs.Remote_Position, ok: bool) {
	if d.nodes[at].count != 2 do return
	batch := evs.member_of_kind(d, at, "batch", .Number) or_return
	token := evs.member_of_kind(d, at, "token", .String) or_return
	p.batch = evs.parse_integer(d.nodes[batch].text) or_return
	p.token = d.nodes[token].text
	return p, true
}

@(private = "file")
ees_checkpoint_remote_fields :: proc(w: ^evs.Writer, op: evs.Remote_Operation, cp: Ees_Checkpoint) {
	evs.put(w, `,"operation":`)
	evs.put_quoted(w, evs.REMOTE_OPERATIONS[op])
	evs.put(w, `,"generation":`)
	evs.put_integer(w, cp.generation)
	evs.put(w, `,"attempt":`)
	evs.put_integer(w, cp.attempt)
	evs.put(w, `,"seen_count":`)
	evs.put_integer(w, i64(cp.seen_count))
	evs.put(w, `,"armed":`)
	evs.put(w, "true" if cp.armed else "false")
	evs.put(w, `,"baseline_issued":`)
	evs.put(w, "true" if cp.baseline_issued else "false")
	for field in ([5][2]string{
		{"credentials", cp.credentials}, {"pins", cp.pins}, {"seen_chain", cp.seen_chain},
		{"seen_key", cp.seen_key}, {"log_generation", cp.log_generation},
	}) {
		evs.put(w, ",")
		evs.put_quoted(w, field[0])
		evs.put(w, ":")
		evs.put_quoted(w, field[1])
	}
}

@(private = "file")
ees_checkpoint_remote_header :: proc(s: ^Ees_Source_Store, d: ^evs.Doc, cp: ^Ees_Checkpoint) -> bool {
	if evs.source_text(d, 0, "operation") != evs.REMOTE_OPERATIONS[s.operation] do return false
	generation := evs.member_of_kind(d, 0, "generation", .Number) or_return
	count := evs.member_of_kind(d, 0, "seen_count", .Number) or_return
	attempt := evs.member_of_kind(d, 0, "attempt", .Number) or_return
	armed := evs.member(d, 0, "armed") or_return
	baseline := evs.member(d, 0, "baseline_issued") or_return
	if (d.nodes[armed].kind != .True && d.nodes[armed].kind != .False) ||
	   (d.nodes[baseline].kind != .True && d.nodes[baseline].kind != .False) {
		return false
	}
	cp.baseline_issued = d.nodes[baseline].kind == .True
	if cp.baseline_issued && (s.operation != .Telegram_Updates || cp.remote_position.batch != 0) do return false
	cp.generation = evs.parse_integer(d.nodes[generation].text) or_return
	cp.attempt = evs.parse_integer(d.nodes[attempt].text) or_return
	n := evs.parse_integer(d.nodes[count].text) or_return
	if n < 0 || n > EES_REMOTE_SEEN_MAX || cp.generation < 0 || cp.attempt < 0 do return false
	cp.armed, cp.seen_count = d.nodes[armed].kind == .True, int(n)
	credentials := evs.member_of_kind(d, 0, "credentials", .String) or_return
	pins := evs.member_of_kind(d, 0, "pins", .String) or_return
	chain := evs.member_of_kind(d, 0, "seen_chain", .String) or_return
	key := evs.member_of_kind(d, 0, "seen_key", .String) or_return
	log := evs.member_of_kind(d, 0, "log_generation", .String) or_return
	cp.credentials, cp.pins = d.nodes[credentials].text, d.nodes[pins].text
	cp.seen_chain, cp.seen_key, cp.log_generation = d.nodes[chain].text, d.nodes[key].text, d.nodes[log].text
	if !evs.remote_digest_string(cp.credentials) || (cp.armed && !evs.remote_digest_string(cp.log_generation)) do return false
	if n == 0 do return cp.seen_chain == "" && cp.seen_key == ""
	return evs.remote_digest_string(cp.seen_chain) && evs.remote_digest_string(cp.seen_key)
}


// A signed relay must recover the replay-store handoff even when the owner
// already has a pending checkpoint. Compare the entire ordered page before
// releasing any head to dispatch. Recovery performs no provider exchange.
ees_remote_verify_recovery :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) {
	r := &reader.remote
	if r.driver.recover == nil || r.attempt == u64(max(i64)) {
		ees_source_disable(reader)
		return
	}
	r.attempt += 1
	request := ees_remote_request(host, reader, cp, a)
	page := ees_remote_recover_owner(host, reader, request)
	ees_remote_verify_recovered(host, reader, cp, request, page, a)
}

// The supplied observation is the one returned by recover. The checkpoint
// holds the trusted ordered page, independent of that observation.
ees_remote_verify_recovered :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint,
	request: evs.Remote_Request, page: evs.Remote_Observation, a: mem.Allocator) {
	r := &reader.remote
	if !ees_remote_controls_current(host, reader, a) do return
	if cp.batch == "" || !ees_remote_owner_ticket(host, reader, request.ticket, page.ticket, &cp.batch) ||
	   request.ticket.predecessor != cp.remote_position {
		ees_source_disable(reader)
		return
	}
	if page.result == .Transient {
		reader.due, r.wait = time.tick_now(), time.Second
		return
	}
	if !ees_remote_exact_page(page, cp.remote_candidate.token, cp.events[:], cp.routes) {
		ees_source_disable(reader)
		return
	}
	r.recovered = true
}

// Check the unchanged request before using a returned observation or invoking
// a destructive driver operation. The predecessor comes from the locked file.
ees_remote_owner_ticket :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, request, returned: evs.Remote_Ticket,
	batch: ^string = nil) -> bool {
	if reader.disabled || request != returned || request.binding != reader.store.binding ||
	   request.generation == 0 || request.attempt == 0 ||
	   request.generation != host.remote.generation || request.attempt != reader.remote.attempt {
		return false
	}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return false
	defer virtual.arena_destroy(&scratch)
	disk, ok := ees_checkpoint_disk(&reader.store, virtual.arena_allocator(&scratch))
	return ok && request.predecessor == disk.remote_position && (batch == nil || batch^ == disk.batch)
}

ees_remote_recover_owner :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, request: evs.Remote_Request) -> evs.Remote_Observation {
	if !ees_remote_controls_current(host, reader, request.allocator) ||
	   !ees_remote_owner_ticket(host, reader, request.ticket, request.ticket) || reader.remote.driver.recover == nil {
		return {ticket = request.ticket, result = .Invalid}
	}
	return reader.remote.driver.recover(request.state, request)
}

ees_relay_prepare_owner :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, request: evs.Remote_Request,
	observation: evs.Remote_Observation) -> Ees_Relay_Prepare {
	if request.state != reader.remote.state || !ees_remote_owner_ticket(host, reader, request.ticket, observation.ticket) ||
	   !ees_remote_recheck(host, reader, request.allocator) {
		return .Denied
	}
	return ees_relay_prepare(request.state, request, observation)
}

// The raw driver reports the retained handoff. An owner request that does
// not match the disk predecessor can observe absence only.
ees_relay_recover_owner :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, request: evs.Remote_Request) -> evs.Remote_Observation {
	if request.state == nil || request.descriptor.operation != .Relay_Verify ||
	   (^Ees_Relay_State)(request.state).options.store != &reader.store ||
	   !ees_remote_controls_current(host, reader, request.allocator) ||
	   request.ticket.generation == 0 || request.ticket.attempt == 0 ||
	   request.ticket.binding != reader.store.binding || request.ticket.generation != host.remote.generation ||
	   request.ticket.attempt != reader.remote.attempt {
		return {ticket = request.ticket, result = .Invalid}
	}
	current := ees_remote_owner_ticket(host, reader, request.ticket, request.ticket)
	return ees_relay_recover_at(request.state, request, current)
}

// Stage the exact observation returned by recovery against independently held
// page evidence. The caller can publish only after this checked boundary.
ees_remote_candidate_from_recovery :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint,
	request: evs.Remote_Request, page: evs.Remote_Observation, expected_token: string,
	expected_events: []string, expected_routes: []evs.Remote_Route, a: mem.Allocator) -> bool {
	if !ees_remote_recheck(host, reader, a) do return false
	staged := cp^
	if cp.batch != "" || !ees_remote_owner_ticket(host, reader, request.ticket, page.ticket, &cp.batch) ||
	   request.ticket.predecessor != cp.remote_position || !ees_remote_exact_page(page, expected_token, expected_events, expected_routes) ||
	   !ees_remote_candidate(host, reader, &staged, page, a, false) {
		ees_source_disable(reader)
		return false
	}
	cp^ = staged
	return true
}

ees_remote_exact_page :: proc(page: evs.Remote_Observation, token: string, events: []string, routes: []evs.Remote_Route) -> bool {
	if page.result != .Page || page.token != token || len(page.events) != len(events) || len(events) != len(routes) do return false
	for event, i in page.events {
		if event.envelope != events[i] || event.route != routes[i] do return false
	}
	return true
}
