#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:slice"
import "core:sys/posix"
import "core:time"
import sch "../../eventschedules"
import evs "../../eventsserve"
import hookintake "../../hookintake"

EES_SOURCE_COUNT :: 8
EES_SOURCE_FLAGS :: posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}

Ees_Reader :: struct {
	binding: evs.Source_Binding,
	relative: string, // watch directory or path below recordings
	rules: string, // JSON of ordered rule identities
	names: [dynamic]string, // relevant runtime frame names, borrowed from config
	store: Ees_Source_Store,
	disabled: bool,
	due: time.Tick,
	input_info: posix.stat_t,
	watch: Ees_Watch,
	recording: Ees_Recording,
	quiet_seen: [dynamic]Ees_Quiet_Event,
}

Ees_Quiet_Event :: struct {
	id, semantic: evs.Digest,
}

Ees_Sources :: struct {
	allocator: mem.Allocator,
	config: ^Ees_Config,
	grants, events: posix.stat_t,
	grant_digest, batch_digest: evs.Digest,
	dir: i32,
	dir_info: posix.stat_t,
	readers: [dynamic]Ees_Reader,
	read_only, fenced, control_failed: bool,
	next, bytes: int,
	input: ^Ees_Stdin, // borrowed from the serve loop while running
}

Ees_Source_Offer :: struct {
	host: ^Ees_Sources,
	reader: ^Ees_Reader,
	cp: ^Ees_Checkpoint,
	a: mem.Allocator,
}

// Resolves only private, relative paths. The returned descriptor is owned.
ees_source_open_path :: proc(root: i32, path: string, directory: bool) -> (i32, Ees_Found) {
	if !evs.source_relative(path) do return -1, .Unsafe
	parent, owned := root, false
	rest := path
	for {
		slash := strings.index_byte(rest, '/')
		last := slash < 0
		part := rest if last else rest[:slash]
		name: [256]u8
		copy(name[:], part)
		is_dir := directory || !last
		flags := EES_SOURCE_FLAGS
		if is_dir do flags += {.DIRECTORY}
		named: posix.stat_t
		result := posix.fstatat(posix.FD(parent), cstring(&name[0]), &named, {.SYMLINK_NOFOLLOW})
		if result != .OK || !(sch.root_admitted(ees_meta(named)) if is_dir else sch.file_admitted(ees_meta(named))) {
			missing := result != .OK && posix.errno() == .ENOENT
			if owned && posix.close(posix.FD(parent)) != .OK do return -1, .Unsafe
			return -1, .Absent if missing else .Unsafe
		}
		child := i32(posix.openat(posix.FD(parent), cstring(&name[0]), flags, {}))
		closed := !owned || posix.close(posix.FD(parent)) == .OK
		if child < 0 do return -1, .Unsafe
		st: posix.stat_t
		if !closed || posix.fstat(posix.FD(child), &st) != .OK ||
		   !ees_same_file(st, named) || !(sch.root_admitted(ees_meta(st)) if is_dir else sch.file_admitted(ees_meta(st))) {
			_ = posix.close(posix.FD(child))
			return -1, .Unsafe
		}
		if last do return child, .Ok
		parent, owned, rest = child, true, rest[slash+1:]
	}
}

@(private = "file")
ees_source_snapshot :: proc(root: i32, name: cstring, a: mem.Allocator) -> (data: []u8, info: posix.stat_t, ok: bool) {
	fd := i32(posix.openat(posix.FD(root), name, EES_SOURCE_FLAGS, {}))
	if fd < 0 do return
	if posix.fstat(posix.FD(fd), &info) != .OK {
		_ = posix.close(posix.FD(fd))
		return
	}
	data, ok = ees_read_stable_config(root, fd, name, 1 << 20, a)
	if ok {
		named: posix.stat_t
		ok = posix.fstatat(posix.FD(root), name, &named, {.SYMLINK_NOFOLLOW}) == .OK && rd_same_snapshot(named, info)
	}
	return
}

@(private = "file")
ees_source_authority_names :: proc(host: ^Ees_Sources) -> bool {
	root := host.config.root_fd
	current, found := ees_open_directory(host.config.root)
	if found != .Ok do return false
	old, new: posix.stat_t
	same := posix.fstat(posix.FD(root), &old) == .OK && posix.fstat(posix.FD(current), &new) == .OK &&
		ees_same_file(old, new) && sch.root_admitted(ees_meta(new))
	if posix.close(posix.FD(current)) != .OK || !same do return false
	if host.dir >= 0 {
		state: posix.stat_t
		if posix.fstatat(posix.FD(root), "sources.v1", &state, {.SYMLINK_NOFOLLOW}) != .OK ||
		   !sch.root_admitted(ees_meta(state)) || !ees_same_file(state, host.dir_info) {
		   return false
		}
	}
	cfg, grant: posix.stat_t
	return posix.fstatat(posix.FD(root), "events.json", &cfg, {.SYMLINK_NOFOLLOW}) == .OK &&
		posix.fstatat(posix.FD(root), "source-grants.json", &grant, {.SYMLINK_NOFOLLOW}) == .OK &&
		rd_same_snapshot(cfg, host.events) && rd_same_snapshot(grant, host.grants)
}

ees_sources_authorized :: proc(host: ^Ees_Sources) -> bool {
	if !ees_source_authority_names(host) do return false
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return false
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	root := host.config.root_fd
	cfg, cfg_id, cfg_ok := ees_source_snapshot(root, "events.json", a)
	if !cfg_ok || !rd_same_snapshot(cfg_id, host.events) || evs.digest_bytes(cfg) != host.config.config_digest do return false
	grants, grant_id, grant_ok := ees_source_snapshot(root, "source-grants.json", a)
	return grant_ok && rd_same_snapshot(grant_id, host.grants) && evs.digest_bytes(grants) == host.grant_digest
}

ees_sources_close :: proc(host: ^Ees_Sources) {
	for &source in host.readers {
		ees_watch_close(&source.watch)
		ees_recording_close(&source.recording)
		delete(source.store.data, host.allocator)
		delete(source.quiet_seen)
		if source.store.lock >= 0 do _ = posix.close(posix.FD(source.store.lock))
	}
	delete(host.readers)
	if host.dir >= 0 do _ = posix.close(posix.FD(host.dir))
}

@(private = "file")
ees_source_kind :: proc(kind: string) -> evs.Source_Adapter {
	return evs.source_adapter(strings.trim_suffix(kind, "-gateway"))
}

@(private = "file")
ees_source_component :: proc(path: string) -> string {
	slash := strings.index_byte(path, '/')
	return path if slash < 0 else path[:slash]
}

@(private = "file")
ees_source_path_conflict :: proc(a, b: string) -> bool {
	if a == "" || b == "" do return false
	if a == b do return true
	shorter, longer := a, b
	if len(a) > len(b) do shorter, longer = b, a
	return len(shorter) < len(longer) && strings.has_prefix(longer, shorter) && longer[len(shorter)] == '/'
}

@(private = "file")
ees_source_watch_allowed :: proc(path: string) -> bool {
	if !evs.source_relative(path) do return false
	component := ees_source_component(path)
	reserved := [?]string{"recordings", "sources.v1", "redispatch.v1", "events.json", "source-grants.json", "receipts.jsonl", "runs"}
	for name in reserved {
		if strings.equal_fold(component, name) do return false
	}
	return true
}

@(private = "file")
ees_source_descriptor :: proc(reader: ^Ees_Reader, doc: ^evs.Doc, node: int, a: mem.Allocator) -> (extra: evs.Digest, ok: bool) {
	b := &reader.binding
	b.endpoint = evs.source_text(doc, node, "base_url")
	b.channel = evs.source_text(doc, node, "channel")
	b.cursor = evs.source_text(doc, node, "cursor_path")
	b.bot = evs.source_text(doc, node, "bot_application_id")
	b.ignore_bots = evs.source_bool(doc, node, "ignore_bots")
	b.ignore_self = evs.source_bool(doc, node, "ignore_self")
	b.require_mention = evs.source_bool(doc, node, "require_mention")
	b.include_fetched = evs.source_bool(doc, node, "include_fetched")
	reader.names = make([dynamic]string, a)
	switch b.adapter {
	case .File_Change:
		return {}, ees_source_watch_allowed(reader.relative) && evs.source_text(doc, node, "path") == reader.relative
	case .Webhooky:
		uuid := evs.source_text(doc, node, "fetch_uuid")
		if uuid == "" do uuid = evs.source_text(doc, node, "fetchUuid")
		plugin, hook := "webhooky", "relay"
		if at, present := evs.member(doc, node, "plugin"); present && doc.nodes[at].kind == .String {
			plugin = doc.nodes[at].text
		}
		if at, present := evs.member(doc, node, "hook"); present && doc.nodes[at].kind == .String {
			hook = doc.nodes[at].text
		}
		if env, present := evs.member_of_kind(doc, node, "env", .Array); present {
			if reserve(&reader.names, doc.nodes[env].count) != nil do return
			for at := doc.nodes[env].first; at != 0; at = doc.nodes[at].sibling {
				append(&reader.names, doc.nodes[at].text)
			}
		} else if _, specified := evs.member(doc, node, "env"); !specified {
			// Defaults used by the pinned companion.
			if reserve(&reader.names, 3) != nil do return
			append(&reader.names, "WEBHOOKY_BASE_URL", "WEBHOOKY_API_KEY", "WEBHOOKY_API_SECRET")
		}
		return evs.digest_fields({uuid, plugin, hook}), uuid != "" && plugin != "" && hook != ""
	case .Telegram, .Discord, .Slack, .Matrix:
		token := evs.source_text(doc, node, "token_env")
		if token == "" || b.endpoint == "" || !evs.source_relative(b.cursor) do return
		if (b.adapter == .Discord || b.adapter == .Slack) && b.channel == "" do return
		if (b.ignore_self || b.require_mention) && b.bot == "" do return
		if _, err := append(&reader.names, token); err != nil do return
		return {}, true
	case .Unknown:
		return
	}
	return
}

@(private = "file")
ees_sources_bind :: proc(host: ^Ees_Sources, grants: ^evs.Doc, a, scratch: mem.Allocator) -> bool {
	c := host.config
	nodes := evs.member_of_kind(&c.doc, 0, "sources", .Array) or_return
	array := evs.member_of_kind(grants, 0, "grants", .Array) or_return
	if c.doc.nodes[nodes].count != len(c.sources) || grants.nodes[array].count > EES_SOURCE_COUNT do return false
	source_nodes, err := make([]int, len(c.sources), scratch)
	if err != nil do return false
	node := c.doc.nodes[nodes].first
	for entry, i in c.sources {
		raw_kind := evs.source_text(&c.doc, node, "kind")
		if node == 0 || entry.id != evs.source_text(&c.doc, node, "id") ||
		   (raw_kind != entry.kind && (ees_source_kind(raw_kind) == .Unknown || ees_source_kind(raw_kind) != ees_source_kind(entry.kind))) {
		   return false
		}
		source_nodes[i] = node
		node = c.doc.nodes[node].sibling
	}
	if node != 0 do return false
	seen, recordings: [EES_SOURCE_COUNT]string
	count := 0
	digest := evs.digest_text(c.config_digest)
	host.readers = make([dynamic]Ees_Reader, host.allocator)
	if reserve(&host.readers, grants.nodes[array].count) != nil do return false
	for row := grants.nodes[array].first; row != 0; row = grants.nodes[row].sibling {
		id := evs.source_text(grants, row, "source_id")
		adapter := evs.source_adapter(evs.source_text(grants, row, "adapter"))
		if id == "" || adapter == .Unknown || evs.source_text(grants, row, "config_sha256") != string(digest[:]) do return false
		for old in seen[:count] {
			if old == id do return false
		}
		seen[count] = id
		count += 1
		at := -1
		for entry, i in c.sources {
			if entry.id == id && ees_source_kind(entry.kind) == adapter do at = i
		}
		if at < 0 do return false
		descriptor := source_nodes[at]
		reader := Ees_Reader{binding = {id = id, adapter = adapter}, store = {lock = -1, dir = -1}}
		if adapter == .File_Change {
			reader.relative = evs.source_text(grants, row, "path")
			if grants.nodes[row].count != 4 || !ees_source_watch_allowed(reader.relative) ||
			   evs.source_text(&c.doc, descriptor, "path") != reader.relative {
			   return false
			}
		} else {
			recording := evs.source_text(grants, row, "recording")
			account := evs.source_text(grants, row, "account")
			if grants.nodes[row].count != 5 || !evs.source_relative(recording) ||
			   account == "" || len(account) > evs.MAX_SOURCE_TOKEN || strings.index_byte(account, 0) >= 0 {
			   return false
			}
			for previous in recordings[:count-1] {
				if previous == recording do return false
			}
			recordings[count-1] = recording
			reader.binding.account = account
			reader.relative = ees_join({"recordings/", recording}, a)
			if reader.relative == "" do return false
		}
		has_rule := false
		rules := evs.writer(a, 1 << 20)
		evs.put(&rules, "[")
		for rule in c.rules {
			if rule.source != id do continue
			if has_rule do evs.put(&rules, ",")
			evs.put_quoted(&rules, rule.id)
			has_rule = true
		}
		evs.put(&rules, "]")
		if rules.failed do return false
		if !has_rule || evs.source_bool(&c.doc, descriptor, "paused") do continue
		reader.rules = string(rules.bytes[:])
		extra := ees_source_descriptor(&reader, &c.doc, descriptor, a) or_return
		fd, found := ees_source_open_path(c.root_fd, reader.relative, adapter == .File_Change)
		if found != .Ok do return false
		st_ok := posix.fstat(posix.FD(fd), &reader.input_info) == .OK
		if posix.close(posix.FD(fd)) != .OK || !st_ok do return false
		for prior in host.readers {
			if ees_same_file(prior.input_info, reader.input_info) || ees_source_path_conflict(prior.binding.cursor, reader.binding.cursor) {
				return false
			}
		}
		b := reader.binding
		reader.store.binding = evs.digest_fields({id, evs.SOURCE_NAMES[adapter], b.account, b.channel, b.endpoint, b.cursor,
			reader.relative, string(extra[:])})
		append(&host.readers, reader)
	}
	return true
}

ees_sources_open :: proc(host: ^Ees_Sources, run: ^Ees_Run, a: mem.Allocator) -> bool {
	host^ = {dir = -1, allocator = context.allocator, config = run.config, read_only = run.opts.read_only}
	if !run.opts.source_grants do return true
	root := run.config.root_fd
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return false
	defer virtual.arena_destroy(&scratch)
	temp := virtual.arena_allocator(&scratch)
	data, cfg_info, cfg_ok := ees_source_snapshot(root, "events.json", temp)
	if !cfg_ok || evs.digest_bytes(data) != run.config.config_digest do return false
	raw, info, read := ees_source_snapshot(root, "source-grants.json", a)
	if !read do return false
	host.events, host.grants, host.grant_digest = cfg_info, info, evs.digest_bytes(raw)
	config_digest := run.config.config_digest
	host.batch_digest = evs.digest_fields({string(config_digest[:]), string(host.grant_digest[:])})
	d := evs.parse(raw, a, evs.MAX_CONFIG_DEPTH) or_return
	version := evs.member_of_kind(&d, 0, "version", .Number) or_return
	if d.nodes[0].kind != .Object || d.nodes[0].count != 2 || d.nodes[version].text != "1" ||
	   !ees_sources_bind(host, &d, a, temp) {
	   return false
	}
	if len(host.readers) == 0 do return true
	if !host.read_only && posix.mkdirat(posix.FD(root), "sources.v1", {.IRUSR, .IWUSR, .IXUSR}) != .OK &&
	   posix.errno() != .EEXIST {
	   return false
	}
	host.dir, _ = ees_source_open_path(root, "sources.v1", true)
	if host.dir < 0 {
		if !host.read_only do return false
		st: posix.stat_t
		if posix.fstatat(posix.FD(root), "sources.v1", &st, {.SYMLINK_NOFOLLOW}) == .OK || posix.errno() != .ENOENT do return false
	} else if posix.fstat(posix.FD(host.dir), &host.dir_info) != .OK || (!host.read_only && !rd_sync(root)) {
		return false
	}
	for &reader in host.readers {
		virtual.arena_free_all(&scratch)
		if !ees_checkpoint_open(host, &reader, temp) do return false
		cp := ees_checkpoint(&reader.store, temp) or_return
		batch := evs.digest_text(host.batch_digest)
		if !ees_checkpoint_shape(&reader, &cp) do return false
		if cp.batch != "" && (cp.batch != string(batch[:]) || cp.rules != reader.rules ||
		   !ees_source_page_valid(&reader, &cp, temp)) {
			return false
		}
	}
	return ees_sources_authorized(host)
}

ees_sources_frame_name :: proc(user: rawptr, name: string) {
	host := (^Ees_Sources)(user)
	for &reader in host.readers {
		for watched in reader.names {
			if watched == name && !reader.disabled do ees_source_disable(&reader)
		}
	}
}

ees_source_effect :: proc(run: ^Ees_Run, log: ^Ees_Log) -> bool {
	current := run.source_offer
	if current == nil do return true
	host, reader := current.host, current.reader
	if host.input != nil && !ees_drain_stdin(host, host.input, current.a) {
		host.control_failed = true
	}
	authorized := !reader.disabled && !host.fenced && !host.control_failed &&
		(host.input == nil || !host.input.pending)
	if authorized && !ees_sources_authorized(host) {
		ees_sources_fence(host)
		authorized = false
	}
	input_current := ees_watch_current(host, reader) if reader.binding.adapter == .File_Change else
		ees_recording_current(host, reader)
	return evs.source_allowed(authorized && input_current && ees_checkpoint_current(&reader.store) &&
		ees_source_log_current(log, host.config.root_fd), hookintake.stop_requested())
}

ees_source_mark :: proc(run: ^Ees_Run, id: string, mark: bool, a: mem.Allocator) -> bool {
	offer := run.source_offer
	if offer == nil do return true
	offer.cp.marker = id if mark else ""
	return ees_checkpoint_save(offer.host, &offer.reader.store, offer.cp^, a)
}

ees_source_preflight :: proc(run: ^Ees_Run, log: ^Ees_Log, rules: []Ees_Rule, d: ^evs.Doc, envelope: evs.Envelope, a: mem.Allocator) -> Ees_Done {
	offer := run.source_offer
	if offer == nil do return .Ok
	if !ees_source_effect(run, log) do return .Stopped
	marker := offer.cp.marker
	marker_found := marker == ""
	has_duplicate := false
	for rule in rules {
		if rule.source != envelope.source_id do continue
		plan := evs.match_and_deduplicate(log.keys[:], {envelope.source_id, envelope.event_id, rule.id}, run.mode, run.opts.read_only)
		if plan.step != .Duplicate do continue
		old := log.receipts[log.physical[plan.existing]]
		id := evs.receipt_id(envelope.source_id, envelope.event_id, rule.id)
		if old.receipt_id != string(id[:]) do return .Log_Failed
		previous, valid := evs.parse(transmute([]u8)old.envelope, a, evs.MAX_CONFIG_DEPTH)
		if !valid do return .Log_Failed
		prior, complete := evs.envelope_full(&previous)
		if !complete || !evs.source_same_content(d, &previous, envelope, prior, offer.reader.binding.adapter == .Matrix, a) do return .Log_Failed
		marker_found |= marker == old.receipt_id
		has_duplicate = true
	}
	if !marker_found do return .Unrecorded
	if has_duplicate && !run.opts.read_only && (!ees_log_sync(log) || !rd_sync(run.config.root_fd)) do return .Uncertain
	if marker != "" && !ees_source_mark(run, marker, false, a) do return .Uncertain
	return .Ok
}

@(private = "file")
ees_source_run_head :: proc(server: ^Ees_Server, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> Ees_Done {
	host := &server.sources
	rendered := cp.events[cp.head]
	d, valid := evs.parse(transmute([]u8)rendered, a, evs.MAX_CONFIG_DEPTH - 1)
	if !valid do return .Log_Failed
	envelope, complete := evs.envelope_full(&d)
	if !complete || evs.admit_envelope(envelope, reader.binding.id, len(rendered)) != .Ok do return .Too_Large
	guard: Ees_Guard
	_ = ees_guard_init(&guard, a)
	offer := Ees_Source_Offer{host = host, reader = reader, cp = cp, a = a}
	server.run.source_offer = &offer
	defer server.run.source_offer = nil
	remembered := false
	quiet: Ees_Quiet_Event
	if host.read_only {
		content, has_content := evs.source_content(&d, envelope, reader.binding.adapter == .Matrix, a)
		if !has_content do return .Too_Large
		quiet = {evs.digest_fields({envelope.event_id}), content}
		for prior in reader.quiet_seen {
			if prior.id != quiet.id do continue
			if prior.semantic != quiet.semantic do return .Log_Failed
			remembered = true
			break
		}
		if !remembered {
			if len(reader.quiet_seen) >= evs.MAX_NODES do return .Full
			if reader.quiet_seen == nil do reader.quiet_seen = make([dynamic]Ees_Quiet_Event, host.allocator)
			if reserve(&reader.quiet_seen, len(reader.quiet_seen) + 1) != nil do return .Memory
		}
	}
	items, suppressed, done := ees_process(&server.run, server.run.config.rules[:], &d, envelope, rendered, &guard)
	if done != .Ok do return done
	fresh := host.read_only && suppressed && len(items) == 0
	for item in items {
		fresh |= !item.duplicate
	}
	if !host.read_only && !rd_sync(host.config.root_fd) do return .Uncertain
	cp.head += 1
	if !ees_source_advance(host, reader, cp, a) do return .Uncertain
	if host.read_only && !remembered do append(&reader.quiet_seen, quiet)
	if fresh && !remembered do _ = evs.limit_step(&server.tracker)
	return .Ok
}

ees_sources_pass :: proc(server: ^Ees_Server, a: mem.Allocator) {
	host := &server.sources
	if host.fenced || host.control_failed || len(host.readers) == 0 || server.tracker.stopped ||
	   hookintake.stop_requested() {
	   return
	}
	reader := &host.readers[host.next]
	store := &host.readers[evs.source_checkpoint_slot(host.next)].store
	host.next = (host.next + 1) % len(host.readers)
	if reader.disabled || (reader.due != {} && time.tick_since(reader.due) < time.Second) do return
	if !ees_source_authority_names(host) {
		ees_sources_fence(host)
		return
	}
	cp, ok := ees_checkpoint(store, a)
	if !ok || !ees_checkpoint_shape(reader, &cp) {
		ees_source_disable(reader)
		return
	}
	if host.input != nil && host.input.pending do return
	if cp.batch == "" {
		result := ees_watch_pass(host, reader, &cp, a) if reader.binding.adapter == .File_Change else
			ees_recording_pass(host, reader, &cp, a)
		if result == .Invalid do ees_source_disable(reader)
		if result == .Idle do reader.due = time.tick_now()
		if result != .Ready do return
		if !ees_sources_authorized(host) {
			ees_sources_fence(host)
			return
		}
		digest := evs.digest_text(host.batch_digest)
		cp.batch, cp.rules = string(digest[:]), reader.rules
		if !ees_source_page_valid(reader, &cp, a) || !ees_checkpoint_save(host, &reader.store, cp, a) do ees_source_disable(reader)
		return
	}
	if !ees_sources_authorized(host) {
		ees_sources_fence(host)
		return
	}
	if reader.binding.adapter != .File_Change {
		verified := ees_recording_verify(host, reader, cp.candidate)
		if verified == .Invalid do ees_source_disable(reader)
		if verified != .Ready do return
	}
	if evs.source_commit_allowed(len(cp.events) - cp.head, cp.marker != "") {
		if !ees_source_advance(host, reader, &cp, a) do ees_source_disable(reader)
		return
	}
	#partial switch ees_source_run_head(server, reader, &cp, a) {
	case .Ok, .Stopped:
	case .Contended, .Busy:
		reader.due = time.tick_now()
	case:
		ees_source_disable(reader)
	}
}

Ees_Observation :: enum { Idle, More, Ready, Invalid }

@(private = "file")
ees_sources_fence :: proc(host: ^Ees_Sources) {
	host.fenced = true
	for &reader in host.readers {
		ees_watch_close(&reader.watch)
		ees_recording_close(&reader.recording)
	}
	_ = ees_write(.Err, "noko: events serve: offline source authority changed\n")
}

ees_source_disable :: proc(reader: ^Ees_Reader) {
	reader.disabled = true
	ees_watch_close(&reader.watch)
	ees_recording_close(&reader.recording)
	_ = ees_write(.Err, "noko: events serve: offline source suspended\n")
}

@(private = "file")
ees_source_advance :: proc(host: ^Ees_Sources, reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> bool {
	state := cp^
	if evs.source_commit_allowed(len(cp.events) - cp.head, cp.marker != "") {
		state = {position = cp.candidate}
		if reader.binding.adapter == .File_Change do reader.due = time.tick_now()
	}
	return ees_checkpoint_save(host, &reader.store, state, a)
}

// Reject unreadable output and conflicting repetitions across the entire page
// before recording the pending batch or executing its first rule.
@(private = "file")
ees_source_page_valid :: proc(reader: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> bool {
	Entry :: struct { id, content: evs.Digest }
	entries, err := make([]Entry, len(cp.events), a)
	if err != nil do return false
	for text, i in cp.events {
		d := evs.parse(transmute([]u8)text, a, evs.MAX_CONFIG_DEPTH - 1) or_return
		e := evs.envelope_full(&d) or_return
		if evs.admit_envelope(e, reader.binding.id, len(text)) != .Ok || !ees_payload_readable(&d, e.payload) do return false
		content := evs.source_content(&d, e, reader.binding.adapter == .Matrix, a) or_return
		entries[i] = {evs.digest_fields({e.event_id}), content}
	}
	slice.sort_by(entries, proc(x, y: Entry) -> bool {
		left, right := x.id, y.id
		return string(left[:]) < string(right[:])
	})
	for i := 1; i < len(entries); i += 1 {
		if entries[i-1].id == entries[i].id && entries[i-1].content != entries[i].content do return false
	}
	return true
}

@(private = "file")
ees_source_log_current :: proc(log: ^Ees_Log, root: i32) -> bool {
	if log.fd < 0 do return true // read-only, with no receipts
	opened, named: posix.stat_t
	return posix.fstat(posix.FD(log.fd), &opened) == .OK &&
		posix.fstatat(posix.FD(root), EES_LOG_NAME, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		sch.file_admitted(ees_meta(opened)) && rd_same_snapshot(opened, named) &&
		ees_same_file(opened, log.snapshot) && opened.st_size == posix.off_t(log.size)
}
