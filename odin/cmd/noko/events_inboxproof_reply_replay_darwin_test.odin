#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import "core:mem"
@(require) import "core:os"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import catalog "../../catalog"
@(require) import evs "../../eventsserve"
@(require) import rh "../../runhost"
@(require) import tr "../../taskreconcile"
@(require) import q "../../../vendor/raven/quint-odin"

when NOKO_INBOXPROOF {
	@(private)
	Inboxproof_Reply_Result :: struct {
		result: string,
		id: rh.Inbound_ID,
	}

	@(private)
	Inboxproof_Reply_Replay :: struct {
		t: ^testing.T,
		a: mem.Allocator,
		server: Ees_Server,
		cfg: Ees_Config,
		reader: ^Ees_Reader,
		input: Ees_Stdin,
		cp, stamped, seen_cp: Ees_Checkpoint,
		offer: Ees_Source_Offer,
		head: Ees_Reply_Head,
		grant: Ees_Reply_Grant,
		b: rh.Inbound_Binding,
		witness: rh.Inbound_Witness,
		receipt: evs.Receipt,
		stores: [2]rh.Inbound_Store,
		custodies: [2]rh.Inbound_Custody,
		probe: Inboxproof_Reply_Probe,
		ids: [2]rh.Inbound_ID,
		db_path: cstring,
		binding: evs.Digest,
		at: tr.Instant,
		send: Inboxproof_Reply_Send,
		admitted, projected: rh.Inbound_ID,
		blocked, rival: string,
		projections, promotions: i64,
		repaired, seen_checked, handoff: bool,
		open: bool,
		log_synced: bool,
	}

	@(private = "file")
	INBOXPROOF_REPLY_ENV := [?]string{"HOME", "NOKO_CATALOG_CONFIG", "NOKO_CATALOG_CONFIG_FD",
		"NOKO_CATALOG_STORE", "NOKO_CATALOG_STORE_FD", "NOKO_CATALOG_PROJECT", "NOKO_CATALOG_PROJECT_FD"}

	@(private = "file")
	inboxproof_reply_environment :: proc(root: string, old: ^[len(INBOXPROOF_REPLY_ENV)]Maybe(string), a: mem.Allocator) -> bool {
		for name, i in INBOXPROOF_REPLY_ENV {
			if value, set := os.lookup_env_alloc(name, a); set do old[i] = value
		}
		for name in INBOXPROOF_REPLY_ENV {
			if !os.unset_env(name) do return false
		}
		return os.set_env("HOME", root) == nil
	}

	@(private = "file")
	inboxproof_reply_restore_env :: proc(t: ^testing.T, old: ^[len(INBOXPROOF_REPLY_ENV)]Maybe(string)) {
		for name, i in INBOXPROOF_REPLY_ENV {
			if value, set := old[i].?; set {
				testing.expect(t, os.set_env(name, value) == nil)
			} else {
				testing.expect(t, os.unset_env(name))
			}
		}
	}

	@(private)
	inboxproof_reply_close_source :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		reader := r.reader
		if reader == nil do return true
		ok := true
		for fd in ([4]i32{reader.store.lock, reader.remote.seen_dir, reader.remote.reservation, reader.remote.account_lock}) {
			if fd >= 0 do ok = (posix.close(posix.FD(fd)) == .OK) && ok
		}
		delete(reader.store.data, r.a)
		delete(reader.remote.seen)
		reader.store = {lock = -1, binding = r.binding, remote = true, operation = reader.remote.descriptor.operation}
		reader.remote.seen_dir, reader.remote.reservation, reader.remote.account_lock = -1, -1, -1
		reader.remote.seen_open, reader.remote.seen = false, nil
		r.server.sources.bytes = 0
		return ok
	}

	@(private = "file")
	inboxproof_reply_lock :: proc(dir: i32, name: cstring, fd: ^i32, info: ^posix.stat_t) -> bool {
		fd^ = i32(posix.openat(posix.FD(dir), name, {.RDWR, .CREAT, .NOFOLLOW, .NONBLOCK, .CLOEXEC}, {.IRUSR, .IWUSR}))
		return fd^ >= 0 && ees_source_lock(fd^) && posix.fstat(posix.FD(fd^), info) == .OK
	}

	@(private)
	inboxproof_reply_open_source :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		host, reader := &r.server.sources, r.reader
		remote := &reader.remote
		if !inboxproof_reply_lock(host.dir, cstring(&remote.reservation_name[0]), &remote.reservation, &remote.reservation_info) do return false
		// Match source startup: only Telegram Updates also owns an account lock.
		if remote.descriptor.operation == .Telegram_Updates &&
		   !inboxproof_reply_lock(host.remote.account_dir, cstring(&remote.account_name[0]), &remote.account_lock, &remote.account_info) {
			return false
		}
		if !ees_checkpoint_open(host, reader, r.a) do return false
		cp, valid := ees_checkpoint(&reader.store, r.a)
		if !valid || !ees_remote_seen_open(host, reader, &cp) do return false
		r.cp = cp
		reader.disabled = false
		return true
	}

	@(private = "file")
	inboxproof_reply_init_source :: proc(r: ^Inboxproof_Reply_Replay, root: string, worker_catalog: bool) -> bool {
		a := r.a
		events, err := strings.concatenate({root, "/.noko/nokoapp/events"}, a)
		if err != nil || os.make_directory_all(events, {.Read_User, .Write_User, .Execute_User}) != nil do return false
		fd, found := ees_open_directory(events)
		if found != .Ok do return false
		r.cfg.root, r.cfg.root_fd = events, fd
		rules, rules_err := make([dynamic]Ees_Rule, a)
		if rules_err != nil do return false
		if _, append_err := append(&rules, Ees_Rule{id = "rule", source = "source", workflow = "chat-test"}); append_err != nil do return false
		r.cfg.rules = rules
		host := &r.server.sources
		host.config, host.input, host.allocator = &r.cfg, &r.input, a
		r.server.run = {config = &r.cfg, source_offer = &r.offer, mode = .Serve}
		r.offer = {host = host, reader = r.reader, cp = &r.cp, a = a}
		r.head = {run = &r.server.run, origin = {ticket = {binding = r.binding, generation = 1},
			route = {r.b.channel, r.b.target}}}
		if !ees_remote_pin_base(host) do return false

		workflow, workflow_err := strings.concatenate({root, "/workflow.json"}, a)
		perm := os.Permissions{.Read_User, .Write_User}
		// The catalog pin authenticates a real local workflow. Runhost gets the
		// synthetic reply binding independently through the controlled authority.
		wire :: `{"format":"noko-local-v1","id":"chat-test","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
		if workflow_err != nil || os.write_entire_file(workflow, r.b.source_bytes if worker_catalog else wire, perm) != nil do return false
		if workflow_register_main({"workflow.json"}) != 0 do return false
		info: posix.stat_t
		config :: `{"sources":[],"rules":[]}`
		grants :: `{"version":2,"grants":[]}`
		if !ees_state_publish(fd, "events.json", transmute([]u8)string(config), &info) do return false
		host.events, r.cfg.config_digest = info, evs.digest_bytes(transmute([]u8)string(config))
		if !ees_state_publish(fd, "source-grants.json", transmute([]u8)string(grants), &info) do return false
		host.grants, host.grant_digest = info, evs.digest_bytes(transmute([]u8)string(grants))
		host.remote.enabled, host.remote.has_credentials = true, true
		host.remote.generation = 1
		channels, channel_err := make([]string, 1, a)
		if channel_err != nil do return false
		channels[0] = r.b.channel
		descriptor := evs.Remote_Descriptor{binding = {id = "source", adapter = .Telegram, account = r.b.account,
			endpoint = r.b.endpoint}, operation = .Telegram_Updates, channels = channels}
		if r.b.platform == .Discord {
			descriptor.binding.adapter, descriptor.operation = .Discord, .Discord_Messages
			descriptor.binding.channel = r.b.channel
		}
		readers, make_err := make([dynamic]Ees_Reader, 1, a)
		if make_err != nil do return false
		host.readers, r.reader = readers, &readers[0]
		r.offer.reader = r.reader
		r.reader^ = {mode = .Remote, binding = descriptor.binding,
			remote = {seen_dir = -1, account_lock = -1, reservation = -1,
				descriptor = descriptor, principal = "123", fingerprint = evs.digest_fields({"anonymous-fixture"}),
				driver = {exchange = proc(_: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation {
					return {ticket = request.ticket, result = .Invalid}
				}}},
			store = {lock = -1, remote = true, operation = descriptor.operation}}
		if worker_catalog && !inboxproof_reply_publish_grant(r) do return false
		if !ees_remote_start(host, {}, a) do return false
		r.binding = r.reader.store.binding
		r.head.origin.ticket.binding = r.binding
		cp := ees_checkpoint(&r.reader.store, a) or_return
		r.cp = cp
		return true
	}

	@(private = "file")
	inboxproof_reply_publish_grant :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		access, found := catalog_cli_root(.Read, "")
		if found != .Ready do return false
		defer catalog_close_root(access.root)
		owner, err := catalog.open_copy(access.root)
		if err != .None do return false
		defer inboxproof_reply_expect(r, catalog.close(&owner) == .None, "close catalog fixture")
		detail, loaded := catalog.registry_detail(&owner, EES_REPLY_CALLER, r.b.key.workflow,
			true, context.allocator, require_complete_file = true)
		if loaded != .None do return false
		defer catalog.release_registry_detail(&detail, context.allocator)
		buffer: [161]u8
		origin, valid := catalog.catalog_origin(owner.root.authority, detail.head.id, buffer[:])
		if !valid do return false
		grant_hash := evs.digest_text(r.server.sources.grant_digest)
		revision := evs.digest_text(evs.Digest(detail.revision))
		wire := fmt.tprintf(`{{"version":1,"grants":[{{"owner":"local:owner","source_id":"source","source_grants_sha256":"%s","account":"%s","channel":"%s","rule_id":"rule","catalog_origin":"%s","workflow_id":"chat-test","sequence":%d,"workflow_sha256":"%s","capability":"telegram.source","operation":"sendMessage"}}]}}`,
			string(grant_hash[:]), r.b.account, r.b.channel, origin, detail.head.sequence, string(revision[:]))
		info: posix.stat_t
		if !ees_state_publish(r.cfg.root_fd, "reply-grants.json", transmute([]u8)wire, &info) do return false
		rows, parsed := ees_reply_grants(transmute([]u8)wire, r.a)
		if !parsed || len(rows) != 1 do return false
		r.grant = rows[0]
		r.grant.input = r.b.input
		r.b.key.origin = r.grant.origin
		r.server.sources.remote.replies = true
		return true
	}

	@(private)
	inboxproof_reply_open_stores :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		for &store in r.stores {
			if rh.inbound_open(&store, r.cfg.root, r.cfg.root_fd) != .Committed do return false
		}
		if !inboxproof_reply_open_probe(&r.probe, &r.stores[1]) do return false
		if r.db_path == nil {
			name, err := strings.clone_to_cstring(r.stores[0].database, r.a)
			if err != nil do return false
			r.db_path = name
		}
		r.open = true
		return true
	}

	@(private)
	inboxproof_reply_close_stores :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		ok := inboxproof_reply_stop_send(r)
		for &custody in r.custodies do ok = rh.inbound_custody_close(&custody) && ok
		ok = inboxproof_reply_close_probe(&r.probe) && ok
		for &store in r.stores do ok = rh.inbound_close(&store) && ok
		if r.head.db_open {
			ok = rh.inbound_close(&r.head.store) && ok
			r.head.db_open = false
		}
		r.open = false
		return ok
	}

	@(private = "file")
	inboxproof_reply_release :: proc(r: ^Inboxproof_Reply_Replay) {
		testing.expect(r.t, inboxproof_reply_close_stores(r))
		testing.expect(r.t, inboxproof_reply_close_source(r))
		host := &r.server.sources
		for fd in ([4]i32{host.remote.account_dir, host.remote.base_fd, host.dir, r.cfg.root_fd}) {
			if fd >= 0 do testing.expect(r.t, posix.close(posix.FD(fd)) == .OK)
		}
	}

	@(private)
	inboxproof_reply_fixture :: proc(t: ^testing.T, path: string, a: mem.Allocator, platform: rh.Inbound_Platform,
		user: rawptr, exercise: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> bool, worker_catalog := false) -> bool {
		parent := ees_env("TMPDIR")
		if !testing.expect(t, ees_absolute(parent), "TMPDIR must be the coordinator's private run directory") do return false
		dir, err := os.make_directory_temp(parent, "inboxproof-reply-*", a)
		if !testing.expect(t, err == nil) do return false
		defer testing.expect(t, os.remove_all(dir) == nil)
		name, name_err := strings.clone_to_cstring(dir, a)
		if !testing.expect(t, name_err == nil) do return false
		resolved: [posix.PATH_MAX]u8
		if !testing.expect(t, posix.realpath(name, &resolved[0]) != nil) do return false
		old: [len(INBOXPROOF_REPLY_ENV)]Maybe(string)
		defer inboxproof_reply_restore_env(t, &old)
		root := string(cstring(&resolved[0]))
		if !testing.expect(t, inboxproof_reply_environment(root, &old, a)) do return false
		cwd, cwd_err := os.get_working_directory(a)
		if !testing.expect(t, cwd_err == nil && os.set_working_directory(root) == nil) do return false
		defer testing.expect(t, os.set_working_directory(cwd) == nil)
		r := Inboxproof_Reply_Replay{t = t, a = a, at = {seconds = 1_800_000_000}, cfg = {root_fd = -1}}
		r.server.sources.dir, r.server.sources.remote.base_fd, r.server.sources.remote.account_dir = -1, -1, -1
		defer inboxproof_reply_release(&r)
		receipt_id := evs.receipt_id("source", "e", "rule")
		envelope, rendered := evs.source_envelope("source", "e", 1, "{}", a)
		if !testing.expect(t, rendered) do return false
		r.receipt = {receipt_id = string(receipt_id[:]), event_id = "e", rule_id = "rule", source_id = "source", envelope = envelope}
		r.b = inboxproof_reply_binding(r.receipt.receipt_id)
		if platform == .Discord {
			r.b.platform, r.b.operation, r.b.channel = .Discord, "channel.messages.create", "4321"
		}
		if !testing.expectf(t, inboxproof_reply_init_source(&r, string(cstring(&resolved[0])), worker_catalog), "%s: reply source fixture", path) do return false
		witness, valid := rh.inbound_binding_witness(r.b)
		if !testing.expect(t, valid) do return false
		r.witness = witness
		r.probe = {t = t, root = r.cfg.root_fd, a = a, at = r.at, receipt = r.receipt, pending = {r.b.key, witness}}
		if !testing.expectf(t, inboxproof_reply_open_stores(&r), "%s: reply SQLite fixture", path) do return false
		return exercise(&r, user)
	}

	@(private = "file")
	Inboxproof_Reply_Product :: struct {
		trace: ^q.Trace,
		path: string,
	}

	inboxproof_replay_reply :: proc(t: ^testing.T, path: string, tr: ^q.Trace, a: mem.Allocator) -> bool {
		platform := rh.Inbound_Platform.Telegram
		// Platform is fixture input. Keep one binding throughout a trace
		// that exercises Discord's character limit at its effect boundary.
		for state in tr.states {
			record, _ := q.expect_record(state)
			row, _ := q.expect_record(q.field_value(record, "row"))
			op, _ := q.expect_string(q.field_value(row, "op"))
			if op != "fence" do continue
			args, _ := q.expect_list(q.field_value(row, "args"))
			input, _ := q.expect_string(args[0])
			if input == "DiscordOver" {
				platform = .Discord
				break
			}
		}
		input := Inboxproof_Reply_Product{tr, path}
		return inboxproof_reply_fixture(t, path, a, platform, &input, inboxproof_reply_run_rows)
	}

	@(private = "file")
	inboxproof_reply_run_rows :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> bool {
		input := (^Inboxproof_Reply_Product)(user)
		for state, index in input.trace.states {
			record, _ := q.expect_record(state)
			row, _ := q.expect_record(q.field_value(record, "row"))
			op, _ := q.expect_string(q.field_value(row, "op"))
			list, _ := q.expect_list(q.field_value(row, "args"))
			args: [3]string
			for item, i in list do args[i], _ = q.expect_string(item)
			got, ok := inboxproof_reply_apply(r, op, args)
			if !testing.expectf(r.t, ok, "%s row %d %s: production operation could not be observed", input.path, index, op) do return false
			actual, read := inboxproof_reply_observe(r)
			if !testing.expectf(r.t, read, "%s row %d %s: could not read reply fixture", input.path, index, op) do return false
			expected, _ := q.expect_record(q.field_value(record, "s"))
			if !inboxproof_reply_compare(r, input.path, index, op, row, expected, got, actual) do return false
		}
		return true
	}
}
