#+test
#+build darwin
package main

@(require) import "core:crypto/cert_store"
@(require) import "core:fmt"
@(require) import "core:mem"
@(require) import "core:mem/virtual"
@(require) import "core:net"
@(require) import "core:os"
@(require) import "core:path/filepath"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import "core:time"
@(require) import catalog "../../catalog"
@(require) import transport "../../connectors/transport"
@(require) import relay "../../connectors/webhooky"
@(require) import evs "../../eventsserve"
@(require) import q "../../../vendor/raven/quint-odin"

when NOKO_INBOXPROOF {
	@(private)
	Relay_Proof :: struct {
		t: ^testing.T,
		a: mem.Allocator,
		dir, route, path, instance, registration, profile: string,
		index: int,
		op: string,
		args: [3]string,
		control: int,
		config: Ees_Config,
		input: Ees_Stdin,
		server: Ees_Server,
		setup: ^transport.Test_Setup,
		db: cstring,
		seconds: i64,
		reader: ^Ees_Reader,
		peer_upgrades, peer_frames, peer_fragments: int,
		tls_active: bool, // a fixture upgrade still needs Finish or Lost
		link: string,
		request: evs.Remote_Request,
		draft: evs.Remote_Observation,
		draft_frame: string,
		draft_stamp: i64,
		page: evs.Remote_Observation, // last recovered page handed to the owner
		page_request: evs.Remote_Request,
		original, alternate: Relay_Proof_Identity,
		history: Relay_Proof_History,
	}

	@(private)
	Relay_Proof_Identity :: struct {
		key, signed, canonical, token, wire: string,
	}

	@(private)
	Relay_Proof_History :: struct {
		accepts, promotions: i64,
		replay: [3]string,
		expiry: i64,
		cursor: evs.Remote_Position,
		had_pending, held, needs_reopen, batch_checked: bool,
	}

	@(private)
	relay_proof_write :: proc(dir: i32, name: cstring, text: string) -> bool {
		fd := posix.openat(posix.FD(dir), name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd < 0 do return false
		ok := rd_write(i32(fd), transmute([]u8)text) && rd_sync(i32(fd))
		return posix.close(fd) == .OK && ok && rd_sync(dir)
	}

	@(private = "file")
	relay_proof_catalog :: proc(root_dir: string, a: mem.Allocator) -> bool {
		// Require the foreground fixture's explicit roots before using catalog APIs.
		for entry in ([2][2]string{{"NOKO_CATALOG_CONFIG", "/catalog-config"}, {"NOKO_CATALOG_STORE", "/catalog-store"}}) {
			path, err := strings.concatenate({root_dir, entry[1]}, a)
			if err != nil || ees_env(entry[0]) != path do return false
		}
		for name in ([]string{"NOKO_CATALOG_CONFIG_FD", "NOKO_CATALOG_STORE_FD", "NOKO_CATALOG_PROJECT", "NOKO_CATALOG_PROJECT_FD"}) {
			if ees_env(name) != "" do return false
		}
		root := catalog_read_root() or_return
		defer catalog_close_root(root)
		st: posix.stat_t
		present := posix.fstatat(posix.FD(root.config_fd), "catalog.authority", &st, {.SYMLINK_NOFOLLOW}) == .OK
		if present do return true
		owner, err := catalog.open(root, .Init, context.allocator)
		if err != .None do return false
		workflow := `{"format":"noko-local-v1","id":"relay-proof","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"fixture"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
		items := [1]catalog.Change_Item{{id = "relay-proof", bytes = transmute([]u8)string(workflow)}}
		reply, imported := catalog.apply(&owner, {principal = "local", author = true}, {0 = 1},
			{intent = .Import, items = items[:], reason = "offline fixture"}, context.allocator)
		catalog.release_receipt(&reply)
		return catalog.close(&owner) == .None && imported == .None
	}

	@(private = "file")
	relay_proof_setup :: proc(p: ^Relay_Proof, fd: i32) -> bool {
		host := &p.server.sources
		a := p.a
		if posix.mkdirat(posix.FD(fd), "events", {.IRUSR, .IWUSR, .IXUSR}) != .OK do return false
		path, err := strings.concatenate({p.dir, "/events"}, a)
		if err != nil do return false
		p.config.root, p.config.directory = path, path
		p.config.root_fd, _ = ees_source_open_path(fd, "events", true)
		if p.config.root_fd < 0 do return false
		p.server.run = {config = &p.config, mode = .Serve}
		host.config, host.input = &p.config, &p.input
		host.remote.enabled, host.remote.has_credentials, host.remote.generation = true, true, 1

		p.config.rules = make([dynamic]Ees_Rule, a)
		if _, alloc := append(&p.config.rules, Ees_Rule{id = "relay-rule", source = "relay", workflow = "relay-proof"}); alloc != nil do return false
		cfg :: `{"sources":[{"id":"relay","kind":"webhooky"}],"rules":[{"id":"relay-rule","source":"relay","workflow":"relay-proof","input_template":{}}]}`
		grants :: `{"version":2,"sources":[]}`
		if !relay_proof_write(p.config.root_fd, "events.json", cfg) ||
		   !relay_proof_write(p.config.root_fd, "source-grants.json", grants) ||
		   !ees_remote_pin_base(host) {
			return false
		}
		cfg_bytes, cfg_info, cfg_ok := ees_source_snapshot(p.config.root_fd, "events.json", a)
		grant_bytes, grant_info, grant_ok := ees_source_snapshot(p.config.root_fd, "source-grants.json", a)
		if !cfg_ok || !grant_ok do return false
		p.config.config_digest, host.events, host.grants = evs.digest_bytes(cfg_bytes), cfg_info, grant_info
		host.grant_digest = evs.digest_bytes(grant_bytes)
		host.batch_digest = evs.digest_fields({cfg, grants})

		names, names_err := make([]string, len(relay.ENV_NAMES), a)
		if names_err != nil do return false
		env_names := relay.ENV_NAMES
		copy(names, env_names[:])
		binding := evs.Source_Binding{adapter = .Webhooky, id = "relay", account = "fixture",
			endpoint = "https://relay.test"}
		d := evs.Remote_Descriptor{binding = binding, operation = .Relay_Verify, names = names,
			scope = "fixture-scope", frame_authority = "127.0.0.1:8443", fetch_uuid = p.route}
		host.readers = make([dynamic]Ees_Reader, host.allocator)
		if _, alloc := append(&host.readers, Ees_Reader{binding = binding, mode = .Remote, rules = `["relay-rule"]`,
			store = {lock = -1, binding = evs.digest_fields({p.dir, binding.id}), remote = true, operation = .Relay_Verify},
			remote = {descriptor = d, driver = ees_relay_driver(), reservation = -1, account_lock = -1, seen_dir = -1}}); alloc != nil {
			return false
		}
		p.reader = &host.readers[0]
		r := &p.reader.remote
		for name, i in names {
			values := [3]string{"https://relay.test", "fixture-api-key", "fixture-api-secret"}
			value, alloc := strings.clone(values[i], host.allocator)
			if alloc != nil do return false
			r.credentials[i] = {name, value}
			r.secret_count += 1
		}
		r.fingerprint = evs.digest_fields({r.credentials[0].value, r.credentials[1].value, r.credentials[2].value})
		instance := ees_remote_registration_id(host, p.reader)
		p.instance, err = strings.clone(string(instance[:]), a)
		if err != nil do return false
		p.registration, err = strings.concatenate({`{"instance":"`, p.instance,
			`","source":"relay","scope":"fixture-scope","kind":"hook","profile":"`, p.profile,
			`","key":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="}`}, a)
		if err != nil do return false
		digest := evs.digest_text(evs.digest_bytes(transmute([]u8)p.registration))
		r.descriptor.registration_sha256, err = strings.clone(string(digest[:]), a)
		if err != nil || !relay_proof_write(fd, "instance", p.instance) ||
		   !relay_proof_write(fd, "profile", p.profile) || !relay_proof_write(fd, "peer-counts", "0 0 0\n") {
			return false
		}
		if posix.mkdirat(posix.FD(fd), "registrations", {.IRUSR, .IWUSR, .IXUSR}) != .OK do return false
		reg := posix.openat(posix.FD(fd), "registrations", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if reg < 0 do return false
		relay_name := evs.digest_text(ees_relay_registration_id(p.instance, r.descriptor))
		leaf, leaf_err := strings.clone_to_cstring(string(relay_name[:]), a)
		owner_leaf, owner_err := strings.clone_to_cstring(p.instance, a)
		ok := leaf_err == nil && owner_err == nil &&
			relay_proof_write(i32(reg), leaf, p.registration) && relay_proof_write(i32(reg), owner_leaf, p.registration)
		if posix.close(reg) != .OK || !ok do return false

		// The read-only production entry pins the real catalog and registration.
		// The replay then takes the production reservation and opens the driver
		// explicitly with the private grant and exact-second clock.
		host.read_only = true
		ok = ees_remote_start(host, {}, a)
		host.read_only = false
		if !ok || !relay_proof_reserve(p) || !relay_proof_open(p) do return false
		if !relay_proof_close(p) do return false
		dbpath, db_err := strings.concatenate({path, "/sources.v1/", string(cstring(&p.reader.store.key[0])), ".relay"}, a)
		if db_err != nil do return false
		p.db, err = strings.clone_to_cstring(dbpath, a)
		return err == nil
	}

	@(private = "file")
	relay_proof_reserve :: proc(p: ^Relay_Proof) -> bool {
		host := &p.server.sources
		if posix.mkdirat(posix.FD(p.config.root_fd), "sources.v1", {.IRUSR, .IWUSR, .IXUSR}) != .OK do return false
		source_dir, found := ees_source_open_path(p.config.root_fd, "sources.v1", true)
		if found != .Ok do return false
		host.dir = source_dir
		r := &p.reader.remote
		copy(r.reservation_name[:], "relay-proof.reservation")
		name := cstring(&r.reservation_name[0])
		fd := posix.openat(posix.FD(host.dir), name, {.RDWR, .CREAT, .NOFOLLOW, .NONBLOCK, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd < 0 do return false
		r.reservation = i32(fd)
		return ees_source_lock(r.reservation) && posix.fstat(fd, &r.reservation_info) == .OK &&
			ees_file_stable(host.dir, name, r.reservation, r.reservation_info) &&
			rd_sync(host.dir) && ees_sources_open_state(host)
	}

	@(private)
	relay_proof_reload_owner :: proc(p: ^Relay_Proof) -> bool {
		host, reader := &p.server.sources, p.reader
		store, r := &reader.store, &reader.remote
		if r.opened do return false
		if r.seen_open {
			seen_dir := r.seen_dir
			r.seen_open, r.seen_dir = false, -1
			if posix.close(posix.FD(seen_dir)) != .OK do return false
		}
		delete(r.seen)
		r.seen = nil
		old_lock := store.lock
		store.lock = -1
		if old_lock >= 0 && posix.close(posix.FD(old_lock)) != .OK do return false
		host.bytes -= len(store.data)
		delete(store.data, host.allocator)
		store.data, store.state_info = nil, {}
		if !ees_checkpoint_open(host, reader, p.a) do return false
		cp := ees_checkpoint(store, p.a) or_return
		return ees_checkpoint_shape(reader, &cp) && ees_remote_open_state(host, reader, &cp, p.a)
	}

	@(private)
	relay_proof_open :: proc(p: ^Relay_Proof) -> bool {
		r := &p.reader.remote
		if r.opened do return false
		r.state, r.opened = relay_proof_open_state(p)
		return r.opened && r.state != nil
	}

	@(private)
	relay_proof_open_state :: proc(p: ^Relay_Proof) -> (rawptr, bool) {
		r := &p.reader.remote
		cp, ok := ees_checkpoint(&p.reader.store, p.a)
		if !ok do return nil, false
		// lifetime: both the main driver and any synchronous recovery probe
		// close before the fixture releases its locked store or exact clock.
		opts := Ees_Relay_Options{descriptor = r.descriptor, binding = p.reader.store.binding,
			instance = p.instance, base_fd = p.server.sources.remote.base_fd, store = &p.reader.store,
			existing_position = cp.remote_position.batch != 0 || cp.batch != "", test = p.setup, test_seconds = &p.seconds}
		return ees_relay_open(opts, context.allocator)
	}

	@(private)
	relay_proof_close :: proc(p: ^Relay_Proof) -> bool {
		r := &p.reader.remote
		ok := !r.opened || r.driver.close(r.state)
		r.state, r.opened, r.recovered = nil, false, false
		if p.tls_active {
			ok = relay_proof_control(p, "Finish") && ok
			p.tls_active = false
		}
		p.link, p.draft_frame, p.draft_stamp = "Closed", "", 0
		p.page, p.page_request, p.draft, p.request = {}, {}, {}, {}
		p.history.batch_checked = false
		return ok
	}

	@(private)
	relay_proof_control :: proc(p: ^Relay_Proof, action: string) -> bool {
		sock, dial := net.dial_tcp_from_address_and_port(net.IP4_Loopback, p.control)
		if dial != nil do return false
		defer testing.expect(p.t, posix.close(posix.FD(sock)) == .OK)
		if net.set_option(sock, .Receive_Timeout, time.Duration(8*time.Second)) != nil ||
		   net.set_option(sock, .Send_Timeout, time.Duration(8*time.Second)) != nil {
			return false
		}
		line, err := strings.concatenate({p.route, " ", action, "\n"}, p.a)
		if err != nil do return false
		for sent := 0; sent < len(line); {
			n, send := net.send_tcp(sock, transmute([]u8)line[sent:])
			if send != nil || n <= 0 do return false
			sent += n
		}
		reply: [1]byte
		n, read := net.recv_tcp(sock, reply[:])
		return read == nil && n == 1 && reply[0] == 'K'
	}

	@(private)
	relay_proof_peer_counts :: proc(p: ^Relay_Proof) -> bool {
		path, err := strings.concatenate({p.dir, "/peer-counts"}, p.a)
		if err != nil do return false
		_, safe := inboxproof_path(path, p.a)
		if !safe do return false
		raw, read := os.read_entire_file(path, p.a)
		want := fmt.tprintf("%d %d %d\n", p.peer_upgrades, p.peer_frames, p.peer_fragments)
		return testing.expectf(p.t, read == nil && string(raw) == want,
			"%s row %d op %s peer counts expected %q actual %q", p.path, p.index, p.op, want, string(raw))
	}

	@(private)
	relay_proof_fixture :: proc(t: ^testing.T, relative: string, a: mem.Allocator,
		run: proc(p: ^Relay_Proof, tr: ^q.Trace, mutant: string) -> bool, tr: ^q.Trace = nil, mutant := "", profile := "svix-v1") -> bool {
		root := ees_env("NOKO_INBOXPROOF_FIXTURE_ROOT")
		port, valid := evs.parse_integer(ees_env("NOKO_INBOXPROOF_FIXTURE_PORT"))
		control, controlled := evs.parse_integer(ees_env("NOKO_INBOXPROOF_RELAY_CONTROL_PORT"))
		if !testing.expectf(t, valid && controlled && port > 0 && port <= 65535 && control > 0 && control <= 65535,
			"%s: missing inboxproof replay loopback fixture", relative) {
			return false
		}
		root_name, pinned := inboxproof_path(root, a)
		st: posix.stat_t
		if !testing.expectf(t, pinned && posix.lstat(root_name, &st) == .OK && posix.S_ISDIR(st.st_mode) &&
		   st.st_uid == posix.geteuid() && u32(transmute(posix._mode_t)st.st_mode) & 0o077 == 0,
		   "%s: missing private replay fixture directory", relative) {
			return false
		}
		ca, ca_err := strings.concatenate({root, "/ca.pem"}, a)
		if ca_err != nil do return false
		_, ca_pinned := inboxproof_path(ca, a)
		if !ca_pinned do return false
		pem, read := os.read_entire_file(ca, a)
		if read != nil do return false
		roots: cert_store.Store
		cert_store.init(&roots, context.allocator)
		defer cert_store.destroy(&roots)
		if cert_store.append_pem(&roots, pem) != nil do return false
		grant := [1]transport.Test_Grant{{host = "relay.test", address = {127, 0, 0, 1}, port = u16(port)}}
		setup := transport.Test_Setup{grants = grant[:], roots = &roots}

		template, tmp_err := strings.concatenate({root, "/replay-XXXXXX"}, a)
		if tmp_err != nil || len(template) >= posix.PATH_MAX do return false
		name: [posix.PATH_MAX]u8
		copy(name[:], template)
		path := posix.mkdtemp(&name[0])
		if path == nil do return false
		defer testing.expect(t, os.remove_all(string(path)) == nil)
		fd := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if fd < 0 do return false
		defer testing.expect(t, posix.close(fd) == .OK)
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
		defer virtual.arena_destroy(&arena)
		p := Relay_Proof{t = t, a = virtual.arena_allocator(&arena), dir = string(path), route = filepath.base(string(path)),
			path = relative, profile = profile, seconds = INBOXPROOF_RELAY_BASE, setup = &setup, control = int(control), link = "Closed",
			config = {root_fd = -1}}
		p.server.sources = {dir = -1, allocator = context.allocator, remote = {base_fd = -1, account_dir = -1}}
		defer {
			if p.reader != nil do testing.expect(t, relay_proof_close(&p))
			testing.expect(t, ees_sources_close(&p.server.sources))
			if p.config.root_fd >= 0 do testing.expect(t, posix.close(posix.FD(p.config.root_fd)) == .OK)
		}
		if !testing.expectf(t, relay_proof_catalog(root, p.a) && relay_proof_setup(&p, i32(fd)), "%s: failed to initialize relay fixture", relative) do return false
		return run(&p, tr, mutant)
	}

}
