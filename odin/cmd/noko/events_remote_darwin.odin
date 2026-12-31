#+build darwin
package main

import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import catalog "../../catalog"
import sch "../../eventschedules"
import hookintake "../../hookintake"
import evs "../../eventsserve"

// Provider state lives until close, after the owner has cancelled and joined
// the exchange. Open, current, recover and settled run on the owner thread.
Ees_Remote_Driver :: struct {
	user: rawptr,
	open: proc(user: rawptr, host: ^Ees_Sources, reader: ^Ees_Reader, a: mem.Allocator) -> (rawptr, bool),
	current: proc(state: rawptr) -> bool,
	recover: proc(state: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation,
	exchange: proc(user: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation,
	admit: proc(state: rawptr, result: evs.Remote_Observation) -> Ees_Done,
	settled: proc(state: rawptr, position: evs.Remote_Position) -> bool,
	notice: proc(state: rawptr) -> string,
	close: proc(state: rawptr) -> bool,
}

Ees_Remote_Drivers :: [evs.Remote_Operation]Ees_Remote_Driver
Ees_Remote_Reply_Validate :: #type proc(host: ^Ees_Sources, raw: []u8, a: mem.Allocator) -> bool

@(private)
ees_remote_registry: Ees_Remote_Drivers
@(private)
ees_remote_registration_failed: bool
@(private)
ees_remote_reply_validator: Ees_Remote_Reply_Validate

// Registration runs only in compiled composition initializers, before main.
ees_remote_register :: proc(op: evs.Remote_Operation, driver: Ees_Remote_Driver) {
	if op == .None || driver.exchange == nil || ees_remote_registry[op].exchange != nil {
		ees_remote_registration_failed = true
		return
	}
	ees_remote_registry[op] = driver
}

ees_remote_register_reply :: proc(validator: Ees_Remote_Reply_Validate) {
	if validator == nil || ees_remote_reply_validator != nil {
		ees_remote_registration_failed = true
		return
	}
	ees_remote_reply_validator = validator
}

Ees_Remote_Origin :: struct {
	base: string,
	base_fd: i32, // borrowed until owner teardown
	descriptor: evs.Remote_Descriptor,
	ticket: evs.Remote_Ticket,
	route: evs.Remote_Route,
	semantic: evs.Digest,
	grant_digest, reply_digest: evs.Digest,
}

Ees_Remote_Owner :: struct {
	enabled, replies: bool,
	base: string,
	base_fd, account_dir: i32,
	base_info, account_info, reply_info: posix.stat_t,
	reply_digest, batch_digest: evs.Digest,
	drivers: Ees_Remote_Drivers,
	generation: u64,
	has_credentials: bool,
	inflight: int,
	scope: evs.Scope,
}

Ees_Remote_Reader :: struct {
	descriptor: evs.Remote_Descriptor,
	driver: Ees_Remote_Driver,
	state: rawptr,
	opened, recovered, baseline_owned: bool,
	credentials: [3]evs.Remote_Value,
	secret_count: int,
	principal: string, // borrows the Telegram credential, or the configured account
	fingerprint: evs.Digest,
	account_lock, reservation: i32,
	account_name, reservation_name: [80]u8,
	account_info, reservation_info, registration_info: posix.stat_t,
	seen_dir: i32,
	seen_info: posix.stat_t,
	seen_open: bool,
	seen: map[evs.Digest]evs.Digest,
	attempt: u64,
	wait: time.Duration,
	job: ^Ees_Remote_Job,
	pins: string,
	catalog_files: Ees_Remote_Catalog_Files,
}

Ees_Remote_Job :: struct {
	request: evs.Remote_Request,
	driver: Ees_Remote_Driver,
	host: ^Ees_Sources,
	reader: ^Ees_Reader,
	worker: ^thread.Thread,
	stdin_active: bool,
	cancel, completed: u32, // atomic, including reads by the transport boundary
	result: evs.Remote_Observation, // read only after joining
	arena: mem.Arena,
	storage: []u8,
}

EES_REMOTE_CREDIT :: EES_SOURCE_STATE_MAX
EES_REMOTE_START_MS :: 30_000

// The shipped command takes the immutable composition registered at init.
ees_remote_drivers :: proc() -> Ees_Remote_Drivers {
	return {} if ees_remote_registration_failed else ees_remote_registry
}

ees_remote_disjoint :: proc(a, b: evs.Remote_Descriptor) -> bool {
	if a.binding.adapter == b.binding.adapter && a.binding.account == b.binding.account &&
	   a.binding.endpoint == b.binding.endpoint {
		// Telegram and Matrix consume account feeds, irrespective of room filters.
		if a.binding.adapter == .Telegram || a.binding.adapter == .Matrix do return false
		if a.binding.adapter == .Webhooky do return a.fetch_uuid != b.fetch_uuid
		for channel in a.channels {
			if evs.remote_has_channel(b, channel) do return false
		}
	}
	if a.binding.account != b.binding.account {
		for name in a.names {
			if name != "WEBHOOKY_BASE_URL" && slice.contains(b.names, name) do return false
		}
	}
	return true
}

ees_remote_private_named :: proc(dir: i32, name: cstring) -> bool {
	fd := i32(posix.openat(posix.FD(dir), name, EES_SOURCE_FLAGS, {}))
	if fd < 0 do return false
	ok := ees_remote_no_acl(fd)
	return posix.close(posix.FD(fd)) == .OK && ok
}

ees_remote_file_private :: proc(host: ^Ees_Sources) -> bool {
	root := host.config.root_fd
	return ees_remote_private_named(root, "events.json") && ees_remote_private_named(root, "source-grants.json") &&
		(!host.remote.replies || ees_remote_private_named(root, "reply-grants.json"))
}

@(private = "file")
ees_remote_secret :: proc(descriptor: evs.Remote_Descriptor, name, value: string) -> bool {
	if !evs.remote_token(value) do return false
	for c in transmute([]u8)value {
		if c < 0x21 || c > 0x7e do return false
	}
	if descriptor.operation == .Telegram_Updates {
		_, valid := evs.remote_telegram_principal(value)
		return valid
	}
	if name == "WEBHOOKY_BASE_URL" do return value == descriptor.binding.endpoint
	return true
}

// The checked visitor commits names only after all requested slots are copied.
// The startup caller wipes partial acquisition on failure before readiness.
ees_remote_frame :: proc(user: rawptr, generation: u64, entries: []evs.Environment_Value) -> bool {
	host := (^Ees_Sources)(user)
	if host.read_only do return true
	if host.remote.has_credentials {
		for entry in entries {
			ees_sources_frame_name(host, entry.name)
		}
		return true
	}
	for &reader in host.readers {
		if reader.mode != .Remote do continue
		r := &reader.remote
		for name in r.descriptor.names {
			found := false
			for entry in entries {
				if entry.name != name do continue
				if entry.is_null || !ees_remote_secret(r.descriptor, name, entry.value) do return false
				value, err := strings.clone(entry.value, host.allocator)
				if err != nil do return false
				r.credentials[r.secret_count] = {name, value}
				r.secret_count += 1
				found = true
				break
			}
			if !found do return false
		}
		fields: [7]string
		fields[0] = "noko.events.credential.v1"
		for entry, i in r.credentials[:r.secret_count] {
			fields[1 + i*2], fields[2 + i*2] = entry.name, entry.value
		}
		r.fingerprint = evs.digest_fields(fields[:1+r.secret_count*2])
		r.principal = r.descriptor.binding.account
		if r.descriptor.operation == .Telegram_Updates {
			r.principal = evs.remote_telegram_principal(r.credentials[0].value) or_return
		}
	}
	host.remote.generation, host.remote.has_credentials = generation, true
	// Local rows retain the name-only revocation semantics even in v2.
	for entry in entries {
		for &reader in host.readers {
			if reader.mode != .Remote && !reader.disabled && slice.contains(reader.names[:], entry.name) {
				ees_source_disable(&reader)
			}
		}
	}
	return true
}

@(private = "file")
ees_remote_lock_named :: proc(dir: i32, name: cstring, info: ^posix.stat_t) -> (i32, bool) {
	fd := i32(posix.openat(posix.FD(dir), name, {.RDWR, .CREAT, .NOFOLLOW, .NONBLOCK, .CLOEXEC}, {.IRUSR, .IWUSR}))
	if fd < 0 do return -1, false
	ok := ees_source_lock(fd) && posix.fstat(posix.FD(fd), info) == .OK &&
		ees_file_stable(dir, name, fd, info^) && ees_remote_no_acl(fd)
	return fd, ok
}

@(private = "file")
ees_remote_lock_name :: proc(out: []u8, domain: string, hash: evs.Digest) {
	key := evs.digest_text(hash)
	copy(out, domain)
	copy(out[len(domain):], key[:])
}

// A manual writer holds the directory's shared lock until it leaves dispatch.
// Startup takes it exclusively while creating reservations. The reservation
// remains after stop because an armed head can still need the receipt log.
ees_remote_manual_enter :: proc(config: ^Ees_Config, id: string) -> (entered, allowed: bool) {
	if !ees_source_lock(config.root_fd, 1 | 4) do return false, false
	dir, found := ees_source_open_path(config.root_fd, "sources.v1", true)
	if found != .Ok do return true, found == .Absent
	name: [80]u8
	ees_remote_lock_name(name[:], "remote-", evs.digest_fields({id}))
	info: posix.stat_t
	status := posix.fstatat(posix.FD(dir), cstring(&name[0]), &info, {.SYMLINK_NOFOLLOW})
	free_slot := status != .OK && posix.errno() == .ENOENT
	return true, posix.close(posix.FD(dir)) == .OK && free_slot
}

ees_remote_manual_leave :: proc(config: ^Ees_Config) -> bool {
	return ees_source_lock(config.root_fd, 8) // LOCK_UN
}

@(private = "file")
ees_remote_binding :: proc(host: ^Ees_Sources, r: ^Ees_Remote_Reader) -> evs.Digest {
	d := &r.descriptor
	b := &d.binding
	channel_digest := evs.digest_fields(d.channels)
	slot_digest := evs.digest_fields(d.names)
	events: posix.stat_t
	if posix.fstat(posix.FD(host.config.root_fd), &events) != .OK do return {}
	owner := evs.writer(context.temp_allocator, 128)
	for id in ([5]i64{i64(posix.geteuid()), i64(host.remote.base_info.st_dev), i64(host.remote.base_info.st_ino),
		i64(events.st_dev), i64(events.st_ino)}) {
		evs.put_integer(&owner, id)
		evs.put(&owner, "/")
	}
	if owner.failed do return {}
	return evs.digest_fields({"noko.events.source.remote.v2", string(owner.bytes[:]), host.remote.base, host.config.root,
		b.id, evs.SOURCE_NAMES[b.adapter], b.account, b.endpoint, r.principal, string(slot_digest[:]), string(channel_digest[:]),
		b.cursor, d.fetch_uuid, evs.REMOTE_OPERATIONS[d.operation], d.scope, d.frame_authority})
}

// Include this digest in the relay tuple when computing the remote owner
// binding. The registration's exact file hash is a separate pin.
ees_relay_registration_id :: proc(instance: string, d: evs.Remote_Descriptor) -> evs.Digest {
	return evs.digest_fields({"noko.webhooky.registration.v1", instance, d.binding.id, d.binding.account,
		d.binding.endpoint, d.fetch_uuid, "webhooky", "relay", d.scope, d.frame_authority})
}

@(private = "file")
ees_remote_overlapping_principal :: proc(a, b: ^Ees_Remote_Reader) -> bool {
	if a.descriptor.binding.account != b.descriptor.binding.account {
		for left in a.credentials[:a.secret_count] {
			for right in b.credentials[:b.secret_count] {
				if left.name != "WEBHOOKY_BASE_URL" && right.name != "WEBHOOKY_BASE_URL" &&
				   left.value == right.value {
					return true
				}
			}
		}
	}
	if a.descriptor.binding.adapter != b.descriptor.binding.adapter do return false
	if a.descriptor.binding.endpoint != b.descriptor.binding.endpoint do return false
	if a.descriptor.operation == .Telegram_Updates do return a.principal == b.principal
	// Identical credentials cannot create a second account feed. For
	// channel-specific APIs, disjoint channels on a single account can coexist.
	if a.fingerprint != b.fingerprint do return false
	if a.descriptor.operation == .Matrix_Sync do return true
	return !ees_remote_disjoint(a.descriptor, b.descriptor)
}

@(private = "file")
ees_remote_pins :: proc(host: ^Ees_Sources, source: string, a: mem.Allocator,
	files: ^Ees_Remote_Catalog_Files = nil) -> (pins: string, ok: bool) {
	access, found := catalog_cli_root(.Read, "")
	if found != .Ready do return
	defer catalog_close_root(access.root)
	if !ees_scope_admitted(host.remote.scope, access.root, host.config.directory) do return
	owner, err := catalog.open_copy(access.root)
	if err != .None do return
	w := evs.writer(a, 1 << 20)
	evs.put(&w, "[[")
	// Both the catalog authority and its descriptor roots pin the resolution.
	authority := evs.digest_text(evs.digest_bytes(owner.root.authority[:]))
	evs.put_quoted(&w, string(authority[:]))
	for id in ([4]u64{owner.root.device, owner.root.inode, owner.root.config_device, owner.root.config_inode}) {
		evs.put(&w, ",")
		evs.put_integer(&w, i64(id))
	}
	evs.put(&w, "]")
	n := 0
	valid := true
	for rule in host.config.rules {
		if rule.source != source do continue
		detail, failure := catalog.registry_detail(&owner, {principal = "local", read = true, source = true},
			rule.workflow, true, context.allocator, require_complete_file = true)
		if failure != .None {
			valid = false
			break
		}
		if !detail.head.active || detail.head.sequence < 1 || detail.head.id != rule.workflow {
			valid = false
		}
		evs.put(&w, ",")
		n += 1
		evs.put(&w, "[")
		evs.put_quoted(&w, rule.id)
		evs.put(&w, ",")
		evs.put_quoted(&w, rule.workflow)
		evs.put(&w, ",")
		evs.put_integer(&w, detail.head.sequence)
		evs.put(&w, ",")
		hash := evs.digest_text(evs.digest_bytes(detail.bytes))
		evs.put_quoted(&w, string(hash[:]))
		evs.put(&w, "]")
		catalog.release_registry_detail(&detail, context.allocator)
		if !valid do break
	}
	evs.put(&w, "]")
	if files != nil do valid = ees_remote_catalog_files(owner.root, files) && valid
	closed, _ := catalog.close_checked(&owner)
	if closed != .Closed || !valid || w.failed || n == 0 do return
	return string(w.bytes[:]), true
}

ees_remote_open_state :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> bool {
	r := &reader.remote
	fingerprint := evs.digest_text(r.fingerprint)
	if reader.store.data == nil {
		if !ees_remote_seen_open(host, reader, cp) do return false
		cp.credentials = clone_remote_hash(&fingerprint, a) or_return
		return ees_checkpoint_save(host, &reader.store, cp^, a)
	}
	if cp.baseline_issued && cp.batch == "" && cp.remote_position.batch == 0 do return false
	if cp.credentials != string(fingerprint[:]) || (cp.batch != "" &&
	   (cp.pins != r.pins || !ees_remote_page_valid(reader, cp, a))) {
		return false
	}
	return ees_remote_seen_open(host, reader, cp)
}

ees_remote_start :: proc(host: ^Ees_Sources, opts: evs.Options, a: mem.Allocator) -> bool {
	if !host.remote.enabled do return true
	host.remote.scope = opts.scope
	host.remote.batch_digest = host.batch_digest
	if !ees_sources_authorized(host) || !ees_remote_base_current(host) || !ees_remote_file_private(host) do return false
	if !host.read_only && (!host.remote.has_credentials || host.input == nil || host.input.pending) do return false
	for &reader, i in host.readers {
		if reader.mode != .Remote do continue
		r := &reader.remote
		if r.descriptor.operation == .Relay_Verify {
			if !ees_remote_pin_registration(host, &reader, a) do return false
			if !host.read_only && (r.driver.admit == nil || r.driver.recover == nil || r.driver.settled == nil) do return false
		}
		r.pins = ees_remote_pins(host, reader.binding.id, a, &r.catalog_files) or_return
		if host.read_only do continue
		if reader.disabled || r.driver.exchange == nil do return false
		for &prior in host.readers[:i] {
			if prior.mode == .Remote && ees_remote_overlapping_principal(&prior.remote, r) do return false
		}
		reader.store.binding = ees_remote_binding(host, r)
		if reader.store.binding == {} do return false
	}
	if host.remote.replies {
		raw, info, ok := ees_source_snapshot(host.config.root_fd, "reply-grants.json", a)
		if !ok || !ees_remote_reply_shape(raw, a) || ees_remote_reply_validator == nil do return false
		host.remote.reply_info, host.remote.reply_digest = info, evs.digest_bytes(raw)
		host.remote.batch_digest = evs.digest_fields({"noko.events.replies.pending.v1",
			string(host.batch_digest[:]), string(host.remote.reply_digest[:])})
		if !ees_remote_reply_validator(host, raw, a) do return false
	}
	if host.read_only do return true
	root := host.config.root_fd
	if !ees_source_lock(root) do return false
	started := ees_remote_reserve(host)
	unlocked := ees_source_lock(root, 8)
	if !started || !unlocked do return false
	for &reader in host.readers {
		if reader.mode != .Remote do continue
		r := &reader.remote
		if r.driver.open != nil {
			state, ok := r.driver.open(r.driver.user, host, &reader, a)
			r.state, r.opened = state, true
			if !ok do return false
		} else {
			r.opened = true
		}
		if r.driver.current != nil && !r.driver.current(r.state) do return false
	}
	return ees_sources_authorized(host)
}

@(private = "file")
ees_remote_reserve :: proc(host: ^Ees_Sources) -> bool {
	root := posix.FD(host.config.root_fd)
	if posix.mkdirat(root, "sources.v1", {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST do return false
	dir, found := ees_source_open_path(i32(root), "sources.v1", true)
	if found != .Ok do return false
	host.dir = dir
	if !ees_remote_no_acl(dir) do return false
	for &reader in host.readers {
		if reader.mode != .Remote do continue
		r := &reader.remote
		ees_remote_lock_name(r.reservation_name[:], "remote-", evs.digest_fields({reader.binding.id}))
		locked: bool
		r.reservation, locked = ees_remote_lock_named(host.dir, cstring(&r.reservation_name[0]), &r.reservation_info)
		if !locked do return false
		if r.descriptor.operation != .Telegram_Updates do continue
		if host.remote.account_dir < 0 && !ees_remote_account_directory(host) do return false
		ees_remote_lock_name(r.account_name[:], "bot-", evs.digest_fields({reader.binding.endpoint, r.principal}))
		r.account_lock, locked = ees_remote_lock_named(host.remote.account_dir, cstring(&r.account_name[0]), &r.account_info)
		if !locked do return false
	}
	return rd_sync(host.dir) && ees_sources_open_state(host)
}

@(private = "file")
ees_remote_account_directory :: proc(host: ^Ees_Sources) -> bool {
	base := host.remote.base_fd
	if posix.mkdirat(posix.FD(base), "inbound-accounts.v1", {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST do return false
	fd, found := ees_source_open_path(base, "inbound-accounts.v1", true)
	if found != .Ok do return false
	host.remote.account_dir = fd
	return posix.fstat(posix.FD(fd), &host.remote.account_info) == .OK && ees_remote_no_acl(fd) && rd_sync(base)
}

@(private = "file")
ees_remote_reply_shape :: proc(raw: []u8, a: mem.Allocator) -> bool {
	d := evs.parse(raw, a, evs.MAX_CONFIG_DEPTH) or_return
	version := evs.member_of_kind(&d, 0, "version", .Number) or_return
	rows := evs.member_of_kind(&d, 0, "grants", .Array) or_return
	if d.nodes[0].count != 2 || d.nodes[version].text != "1" || d.nodes[rows].count > 100 do return false
	for row := d.nodes[rows].first; row != 0; row = d.nodes[row].sibling {
		if d.nodes[row].kind != .Object || d.nodes[row].count != 12 do return false
		for name in ([]string{"owner", "source_id", "source_grants_sha256", "account", "channel", "rule_id",
			"catalog_origin", "workflow_id", "workflow_sha256", "capability", "operation"}) {
			if evs.source_text(&d, row, name) == "" do return false
		}
		sequence := evs.member_of_kind(&d, row, "sequence", .Number) or_return
		n := evs.parse_integer(d.nodes[sequence].text) or_return
		if n < 1 || !evs.remote_digest_string(evs.source_text(&d, row, "source_grants_sha256")) ||
		   !evs.remote_digest_string(evs.source_text(&d, row, "workflow_sha256")) {
			return false
		}
	}
	return true
}

@(private = "file")
ees_remote_locks_current :: proc(host: ^Ees_Sources, reader: ^Ees_Reader) -> bool {
	r := &reader.remote
	if r.reservation < 0 || !ees_file_stable(host.dir, cstring(&r.reservation_name[0]), r.reservation, r.reservation_info) ||
	   !ees_remote_no_acl(r.reservation) || !ees_checkpoint_current(&reader.store) ||
	   !ees_remote_no_acl(reader.store.lock) || !ees_remote_seen_current(host, reader) {
		return false
	}
	if r.account_lock < 0 do return r.descriptor.operation != .Telegram_Updates
	named: posix.stat_t
	return posix.fstatat(posix.FD(host.remote.base_fd), "inbound-accounts.v1", &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		ees_same_file(named, host.remote.account_info) && sch.root_admitted(ees_meta(named)) &&
		ees_remote_no_acl(host.remote.account_dir) &&
		ees_file_stable(host.remote.account_dir, cstring(&r.account_name[0]), r.account_lock, r.account_info) &&
		ees_remote_no_acl(r.account_lock)
}

ees_remote_current :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, a: mem.Allocator) -> bool {
	r := &reader.remote
	if reader.disabled || host.fenced || host.control_failed || hookintake.stop_requested() ||
	   !host.remote.has_credentials || host.input == nil || host.input.pending ||
	   !ees_remote_base_current(host) || !ees_remote_file_private(host) || !ees_remote_locks_current(host, reader) {
		return false
	}
	if host.remote.replies {
		bytes, info, ok := ees_source_snapshot(host.config.root_fd, "reply-grants.json", a)
		if !ok || !rd_same_snapshot(host.remote.reply_info, info) || evs.digest_bytes(bytes) != host.remote.reply_digest do return false
	}
	if r.driver.current != nil && !r.driver.current(r.state) do return false
	if r.descriptor.operation == .Relay_Verify && !ees_remote_registration_current(host, reader) do return false
	current := ees_remote_pins(host, reader.binding.id, a) or_return
	return current == r.pins
}

// The loop's poll can predate a completed exchange or a durable write.
// Only the owner drains frames, including frames received during validation.
ees_remote_controls_current :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, a: mem.Allocator) -> bool {
	if host.control_failed do return false
	if host.input == nil || !ees_drain_stdin(host, host.input, a) {
		host.control_failed = true
		return false
	}
	return !host.input.pending && !host.fenced && !reader.disabled && !hookintake.stop_requested()
}

ees_remote_recheck :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, a: mem.Allocator) -> bool {
	if !ees_remote_controls_current(host, reader, a) do return false
	current := ees_sources_authorized(host) && ees_remote_current(host, reader, a)
	return ees_remote_controls_current(host, reader, a) && current
}

ees_remote_origin :: proc(run: ^Ees_Run) -> (origin: Ees_Remote_Origin, ok: bool) {
	offer := run.source_offer
	if offer == nil || offer.reader.mode != .Remote || offer.host.read_only ||
	   !offer.host.remote.replies || offer.reader.disabled || run.mode != .Serve {
		return
	}
	r := &offer.reader.remote
	cp := offer.cp
	#partial switch r.descriptor.operation {
	case .Telegram_Updates, .Discord_Messages, .Slack_History:
		if cp.head >= len(cp.routes) || !cp.armed do return
		semantic, found := ees_remote_decode_digest(cp.semantics[cp.head])
		if !found do return
		return {
			base = offer.host.remote.base, base_fd = offer.host.remote.base_fd, descriptor = r.descriptor,
			ticket = {offer.reader.store.binding, offer.host.remote.generation, u64(cp.attempt), cp.remote_position},
			route = cp.routes[cp.head], semantic = semantic,
			grant_digest = offer.host.grant_digest, reply_digest = offer.host.remote.reply_digest,
		}, true
	}
	return
}

ees_remote_reply_current :: proc(run: ^Ees_Run, origin: Ees_Remote_Origin) -> bool {
	current := ees_remote_origin(run) or_return
	offer := run.source_offer
	return current.ticket == origin.ticket && current.route == origin.route &&
		current.semantic == origin.semantic && current.grant_digest == origin.grant_digest && current.reply_digest == origin.reply_digest &&
		ees_remote_recheck(offer.host, offer.reader, offer.a)
}

// Borrows the admitted secret slots during the current checked offer. The
// reply owner checks its independent grant and committed attempt before use.
ees_remote_reply_credentials :: proc(run: ^Ees_Run, origin: Ees_Remote_Origin) -> (values: []evs.Remote_Value, ok: bool) {
	if !ees_remote_reply_current(run, origin) do return
	r := &run.source_offer.reader.remote
	return r.credentials[:r.secret_count], true
}

ees_remote_cancel :: proc(r: ^Ees_Remote_Reader) {
	if r.job != nil do sync.atomic_store(&r.job.cancel, 1)
}

@(private = "file")
ees_remote_worker_cancelled :: proc(user: rawptr) -> bool {
	job := (^Ees_Remote_Job)(user)
	if sync.atomic_load(&job.cancel) != 0 || hookintake.stop_requested() do return true
	// These fields, including the checkpoint predecessor and lock descriptors,
	// are immutable for the lifetime of this worker.
	host, reader := job.host, job.reader
	control := posix.pollfd{fd = posix.FD(0), events = {.IN}}
	polled := posix.poll(&control, 1, 0) if job.stdin_active else 0
	cancel := polled < 0 || (polled > 0 && (control.revents & {.IN, .ERR, .NVAL}) != {}) ||
		!ees_remote_catalog_current(&reader.remote.catalog_files) || !ees_source_authority_names(host) || !ees_remote_base_current(host) ||
		!ees_remote_locks_current(host, reader) || !ees_remote_reply_named(host)
	if reader.remote.descriptor.operation == .Relay_Verify {
		cancel ||= !ees_remote_registration_current(host, reader)
	}
	if cancel do sync.atomic_store(&job.cancel, 1)
	return cancel
}

@(private = "file")
Ees_Remote_Work :: struct { job: ^Ees_Remote_Job }

@(private = "file")
ees_remote_exchange :: proc(work: Ees_Remote_Work) {
	job := work.job
	if !ees_remote_worker_cancelled(job) {
		job.result = job.driver.exchange(job.driver.user, job.request)
	}
	sync.atomic_store(&job.completed, 1)
}

@(private = "file")
ees_remote_job_free :: proc(host: ^Ees_Sources, r: ^Ees_Remote_Reader) {
	job := r.job
	if job == nil do return
	if job.worker != nil {
		sync.atomic_store(&job.cancel, 1)
		thread.destroy(job.worker)
	}
	mem.zero_explicit(raw_data(job.storage), job.arena.peak_used)
	delete(job.storage, host.allocator)
	host.remote.inflight -= EES_REMOTE_CREDIT
	free(job, host.allocator)
	r.job = nil
}

ees_remote_reap_cancelled :: proc(host: ^Ees_Sources, reader: ^Ees_Remote_Reader) {
	if reader.job != nil && sync.atomic_load(&reader.job.completed) != 0 {
		ees_remote_job_free(host, reader)
	}
}

ees_remote_stop :: proc(host: ^Ees_Sources) {
	for &reader in host.readers {
		if reader.mode == .Remote do ees_remote_cancel(&reader.remote)
	}
	for &reader in host.readers {
		if reader.mode == .Remote do ees_remote_job_free(host, &reader.remote)
	}
}

ees_remote_close :: proc(host: ^Ees_Sources) -> bool {
	if !host.remote.enabled do return true
	ees_remote_stop(host)
	ok := true
	for &reader in host.readers {
		if reader.mode != .Remote do continue
		r := &reader.remote
		if r.opened && r.driver.close != nil do ok = r.driver.close(r.state) && ok
		r.opened = false
		for &credential in r.credentials[:r.secret_count] {
			mem.zero_explicit(raw_data(credential.value), len(credential.value))
			delete(credential.value, host.allocator)
			credential = {}
		}
		r.secret_count, r.principal = 0, ""
		mem.zero_explicit(&r.fingerprint, size_of(r.fingerprint))
		delete(r.seen)
		r.seen = nil
		if r.seen_open {
			ok = (posix.close(posix.FD(r.seen_dir)) == .OK) && ok
			r.seen_open = false
		}
		if r.account_lock >= 0 {
			ok = (posix.close(posix.FD(r.account_lock)) == .OK) && ok
			r.account_lock = -1
		}
		if r.reservation >= 0 {
			ok = (posix.close(posix.FD(r.reservation)) == .OK) && ok
			r.reservation = -1
		}
	}
	if host.remote.account_dir >= 0 {
		ok = (posix.close(posix.FD(host.remote.account_dir)) == .OK) && ok
		host.remote.account_dir = -1
	}
	if host.remote.base_fd >= 0 {
		ok = (posix.close(posix.FD(host.remote.base_fd)) == .OK) && ok
		host.remote.base_fd = -1
	}
	return ok
}

ees_remote_request :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint,
	a: mem.Allocator, cancel_user: rawptr = nil) -> evs.Remote_Request {
	r := &reader.remote
	return {
		ticket = {reader.store.binding, host.remote.generation, r.attempt, cp.remote_position},
		descriptor = r.descriptor, credentials = r.credentials[:r.secret_count],
		now = time.time_to_unix(time.now()), state = r.state, allocator = a,
		cancelled = ees_remote_worker_cancelled if cancel_user != nil else nil, cancel_user = cancel_user,
	}
}

@(private = "file")
ees_remote_issue :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> bool {
	r := &reader.remote
	if r.attempt == u64(max(i64)) do return false
	if host.remote.inflight > EES_SOURCE_BYTES_MAX - EES_REMOTE_CREDIT do return true
	job, err := new(Ees_Remote_Job, host.allocator)
	if err != nil do return false
	storage, storage_err := make([]u8, EES_REMOTE_CREDIT, host.allocator)
	if storage_err != nil {
		free(job, host.allocator)
		return false
	}
	r.job, job.storage, job.host, job.reader, job.driver = job, storage, host, reader, r.driver
	job.stdin_active = host.input != nil && host.input.active
	host.remote.inflight += EES_REMOTE_CREDIT
	if r.descriptor.operation == .Telegram_Updates && cp.remote_position.batch == 0 {
		if !cp.baseline_issued {
			cp.baseline_issued = true
			r.baseline_owned = ees_checkpoint_save(host, &reader.store, cp^, a)
		}
		if !r.baseline_owned {
			ees_remote_job_free(host, r)
			return false
		}
	}
	r.attempt += 1
	mem.arena_init(&job.arena, storage)
	job_allocator := mem.arena_allocator(&job.arena)
	job.request = ees_remote_request(host, reader, cp, job_allocator, job)
	// Decoded checkpoint strings belong to the serve pass. The exchange and
	// any admission retry keep their original ticket in the job arena.
	if cp.remote_position.token != "" {
		token, token_err := strings.clone(cp.remote_position.token, job_allocator)
		if token_err != nil {
			ees_remote_job_free(host, r)
			return false
		}
		job.request.ticket.predecessor.token = token
	}
	// lifetime: the source owner joins before releasing the stable heap job,
	// reader slots, credentials, allocator storage or driver state.
	job.worker = thread.create_and_start_with_poly_data(Ees_Remote_Work{job}, ees_remote_exchange)
	if job.worker == nil {
		ees_remote_job_free(host, r)
		return false
	}
	return true
}

@(private = "file")
ees_remote_ready_for_poll :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint) -> bool {
	if cp.remote_position.batch == max(i64) || cp.seen_count >= EES_REMOTE_SEEN_MAX ||
	   EES_SOURCE_BYTES_MAX - (host.bytes - len(reader.store.data)) < EES_SOURCE_STATE_MAX {
		return false
	}
	log: posix.stat_t
	status := posix.fstatat(posix.FD(host.config.root_fd), EES_LOG_NAME, &log, {.SYMLINK_NOFOLLOW})
	if status != .OK do return posix.errno() == .ENOENT
	return sch.file_admitted(ees_meta(log)) && log.st_size < evs.MAX_LOG_BYTES
}

ees_remote_pass :: proc(server: ^Ees_Server, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) {
	host := &server.sources
	r := &reader.remote
	if host.read_only do return
	if !ees_sources_authorized(host) {
		ees_sources_fence(host)
		return
	}
	if host.input == nil || host.input.pending {
		ees_remote_cancel(r)
		return
	}
	if !ees_remote_base_current(host) || !ees_remote_locks_current(host, reader) || !ees_remote_reply_named(host) ||
	   (r.descriptor.operation == .Relay_Verify && !ees_remote_registration_current(host, reader)) {
		ees_source_disable(reader)
		return
	}
	if !ees_remote_catalog_current(&r.catalog_files) {
		ees_source_disable(reader)
		return
	}
	if !ees_remote_current(host, reader, a) {
		ees_remote_cancel(r)
		ees_remote_reap_cancelled(host, r)
		return
	}
	if !ees_remote_controls_current(host, reader, a) {
		ees_remote_cancel(r)
		ees_remote_reap_cancelled(host, r)
		return
	}
	if cp.batch != "" {
		if !r.recovered && r.descriptor.operation == .Relay_Verify {
			if r.wait > 0 && time.tick_since(reader.due) < r.wait do return
			ees_remote_verify_recovery(host, reader, cp, a)
			return
		}
		ees_remote_pending(server, reader, cp, a)
		return
	}
	if r.job != nil {
		job := r.job
		if sync.atomic_load(&job.completed) == 0 do return
		if job.worker != nil {
			thread.destroy(job.worker)
			job.worker = nil
			if r.driver.notice != nil {
				if message := r.driver.notice(r.state); message != "" {
					_ = ees_write(.Err, message)
				}
			}
		}
		if !ees_remote_controls_current(host, reader, a) do ees_remote_cancel(r)
		if sync.atomic_load(&job.cancel) == 0 {
			if !ees_remote_accept(server, reader, cp, job.result, job.request.ticket, a) do return
		} else if cp.baseline_issued && cp.remote_position.batch == 0 {
			ees_source_disable(reader)
		}
		ees_remote_job_free(host, r)
		return
	}
	if r.wait > 0 && time.tick_since(reader.due) < r.wait do return
	if !r.recovered && r.driver.recover != nil {
		if r.attempt == u64(max(i64)) {
			ees_source_disable(reader)
			return
		}
		r.attempt += 1
		request := ees_remote_request(host, reader, cp, a)
		result := ees_remote_recover_owner(host, reader, request)
		if !ees_remote_accept(server, reader, cp, result, request.ticket, a) do return
		r.recovered = !reader.disabled && (result.result == .Idle || result.result == .Page)
		return
	}
	if ees_remote_ready_for_poll(host, reader, cp) && ees_remote_controls_current(host, reader, a) &&
	   !ees_remote_issue(host, reader, cp, a) {
		ees_source_disable(reader)
	}
}

@(private = "file")
ees_remote_pending :: proc(server: ^Ees_Server, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) {
	host := &server.sources
	if evs.source_commit_allowed(len(cp.events)-cp.head, cp.marker != "") {
		if !ees_source_advance(host, reader, cp, a) do ees_source_disable(reader)
		return
	}
	if reader.due != {} && time.tick_since(reader.due) < reader.remote.wait do return
	if cp.pins != reader.remote.pins || !ees_remote_page_valid(reader, cp, a) {
		ees_source_disable(reader)
		return
	}
	d := evs.parse(transmute([]u8)cp.events[cp.head], a, evs.MAX_CONFIG_DEPTH-1) or_else {}
	if len(d.nodes) == 0 {
		ees_source_disable(reader)
		return
	}
	e, valid := evs.envelope_full(&d)
	if !valid {
		ees_source_disable(reader)
		return
	}
	checked := ees_remote_check_page_log(server, reader, cp, a)
	if checked != .Ok {
		if checked != .Contended && checked != .Busy do ees_source_disable(reader)
		return
	}
	known, ready := ees_remote_seen_before_head(host, reader, cp, e, a)
	if !ready {
		ees_source_disable(reader)
		return
	}
	if !ees_remote_controls_current(host, reader, a) do return
	if known {
		cp.head += 1
		if !ees_source_advance(host, reader, cp, a) do ees_source_disable(reader)
		return
	}
	#partial switch ees_source_run_head(server, reader, cp, a) {
	case .Ok, .Stopped:
	case .Busy, .Contended, .Full, .Memory:
		reader.due, reader.remote.wait = time.tick_now(), time.Second
	case:
		ees_source_disable(reader)
	}
}

// A result kept for log contention must stay owned by its completed job.
// The round robin can continue while the next owner pass retries admission.
@(private = "file")
ees_remote_accept :: proc(server: ^Ees_Server, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, result: evs.Remote_Observation,
	ticket: evs.Remote_Ticket, a: mem.Allocator) -> bool {
	host := &server.sources
	r := &reader.remote
	if !ees_remote_controls_current(host, reader, a) {
		return false
	}
	if len(result.evidence) > 8*1024*1024 || (len(result.evidence) != 0 &&
	   (r.descriptor.operation != .Relay_Verify || result.result != .Page)) {
		ees_source_disable(reader)
		return true
	}
	if !ees_remote_owner_ticket(host, reader, ticket, result.ticket) || ticket.predecessor != cp.remote_position {
		ees_source_disable(reader)
		return true
	}
	switch result.result {
	case .Idle, .Transient, .Continue:
		if len(result.events) != 0 || result.token != "" || result.delay_ms < 0 || result.delay_ms > 60_000 ||
		   (cp.baseline_issued && result.result == .Idle) {
			ees_source_disable(reader)
		} else {
			delay := result.delay_ms if result.result == .Continue else max(result.delay_ms, 1000 if result.result == .Idle else 100)
			reader.due, r.wait = time.tick_now(), time.Duration(delay)*time.Millisecond
		}
	case .Page:
		unchanged := cp.remote_position.batch > 0 && cp.remote_position.token == result.token
		if !ees_remote_candidate(host, reader, cp, result, a, unchanged) {
			ees_source_disable(reader)
			return true
		}
		all_indexed := false
		#partial switch ees_remote_check_page_log(server, reader, cp, a, &all_indexed) {
		case .Contended, .Busy, .Full: return false
		case .Ok:
			if r.descriptor.operation == .Relay_Stream && (all_indexed || unchanged) {
				// Reconnect has no upstream cursor. Any already settled relay
				// ID may be replayed, not just the last checkpoint token.
				if !all_indexed {
					ees_source_disable(reader)
				} else {
					reader.due, r.wait = {}, 0
				}
				return true
			}
			if unchanged {
				if !ees_remote_all_seen(reader, cp, a) do ees_source_disable(reader)
				reader.due, r.wait = time.tick_now(), time.Second
				return true
			}
			if !ees_remote_recheck(host, reader, a) do return false
			if r.driver.admit != nil {
				#partial switch r.driver.admit(r.state, result) {
				case .Busy, .Contended, .Full: return false
				case .Ok:
				case:
					ees_source_disable(reader)
					return true
				}
			}
			if !ees_remote_recheck(host, reader, a) do return false
			if !ees_source_save(host, reader, cp^, a, .Candidate) do ees_source_disable(reader)
			reader.due, r.wait = {}, 0
		case: ees_source_disable(reader)
		}
	case .None, .Denied, .Invalid, .Unknown:
		ees_source_disable(reader)
	}
	return true
}

@(private)
ees_remote_candidate :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, result: evs.Remote_Observation,
	a: mem.Allocator, unchanged: bool) -> bool {
	op := reader.remote.descriptor.operation
	relay := op == .Relay_Stream || op == .Relay_Verify
	if cp.remote_position.batch == max(i64) ||
	   len(result.events) > (1000 if op == .Matrix_Sync else evs.MAX_SOURCE_MESSAGES) ||
	   (cp.remote_position.batch == 0 && !relay && len(result.events) != 0) {
		return false
	}
	cp.remote_candidate = {cp.remote_position.batch+1, result.token}
	if !unchanged && !evs.remote_advances(op, cp.remote_position, cp.remote_candidate, reader.binding.id) do return false
	cp.events = make([dynamic]string, a)
	n := len(result.events)
	if reserve(&cp.events, n) != nil do return false
	routes, route_err := make([]evs.Remote_Route, n, a)
	semantics, semantic_err := make([]string, n, a)
	if route_err != nil || semantic_err != nil do return false
	cp.routes, cp.semantics = routes, semantics
	total := 0
	for event, i in result.events {
		if len(event.envelope) > evs.MAX_SOURCE_RECORD - total do return false
		total += len(event.envelope)
		d := evs.parse(transmute([]u8)event.envelope, a, evs.MAX_CONFIG_DEPTH-1) or_return
		e := evs.envelope_full(&d) or_return
		digest := evs.source_content(&d, e, op == .Matrix_Sync, a) or_return
		hash := evs.digest_text(digest)
		cp.semantics[i] = clone_remote_hash(&hash, a) or_return
		cp.routes[i] = event.route
		append(&cp.events, event.envelope)
	}
	digest := evs.digest_text(host.remote.batch_digest)
	cp.batch = clone_remote_hash(&digest, a) or_return
	if result.ticket.attempt > u64(max(i64)) do return false
	cp.rules, cp.pins, cp.generation, cp.attempt = reader.rules, reader.remote.pins, i64(result.ticket.generation), i64(result.ticket.attempt)
	return ees_remote_page_valid(reader, cp, a)
}
