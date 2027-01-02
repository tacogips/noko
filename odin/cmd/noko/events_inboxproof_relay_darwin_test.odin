#+test
#+build darwin
package main

@(require) import "core:crypto/cert_store"
@(require) import "core:fmt"
@(require) import "core:mem"
@(require) import "core:mem/virtual"
@(require) import "core:os"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import transport "../../connectors/transport"
@(require) import relay "../../connectors/webhooky"
@(require) import evs "../../eventsserve"
@(require) import hook "../../hookintake"

when NOKO_INBOXPROOF {
	@(private = "file")
	INBOXPROOF_BASE :: 2_000_000_000
	@(private = "file")
	INBOXPROOF_ORIGIN :: "https://relay.test"

	@(private = "file")
	INBOXPROOF_REGISTRATION :: `{"instance":"fixture","source":"relay","scope":"fixture-scope","kind":"hook","profile":"svix-v1","key":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="}`

	@(private = "file")
	inboxproof_relay_registration :: proc(base: i32, d: ^evs.Remote_Descriptor, a: mem.Allocator) -> bool {
		wire := transmute([]u8)string(INBOXPROOF_REGISTRATION)
		hash := evs.digest_text(evs.digest_bytes(wire))
		registration, err := strings.clone(string(hash[:]), a)
		if err != nil do return false
		d.registration_sha256 = registration
		id := evs.digest_text(ees_relay_registration_id("fixture", d^))
		name: [65]u8
		copy(name[:], id[:])
		if posix.mkdirat(posix.FD(base), "registrations", {.IRUSR, .IWUSR, .IXUSR}) != .OK do return false
		dir := posix.openat(posix.FD(base), "registrations", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if dir < 0 do return false
		fd := posix.openat(dir, cstring(&name[0]), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		wrote := false
		if fd >= 0 {
			wrote = rd_write(i32(fd), wire) && rd_sync(i32(fd))
			wrote = posix.close(fd) == .OK && wrote
		}
		synced := rd_sync(i32(dir))
		return posix.close(dir) == .OK && wrote && synced
	}

	@(private = "file")
	inboxproof_relay_connect :: proc(t: ^testing.T, options: Ees_Relay_Options, a: mem.Allocator, owner: ^rawptr) -> bool {
		opened: bool
		owner^, opened = ees_relay_open(options, a)
		return testing.expect(t, opened && owner^ != nil, "failed to open the pinned inboxproof relay")
	}

	@(private = "file")
	inboxproof_relay_room :: proc(t: ^testing.T, root: string, setup: ^transport.Test_Setup, full: bool) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		a := virtual.arena_allocator(&arena)
		template, err := strings.concatenate({root, "/owner.XXXXXX"}, a)
		if !testing.expect(t, err == nil && len(template) < posix.PATH_MAX) do return
		name: [posix.PATH_MAX]u8
		copy(name[:], template)
		path := posix.mkdtemp(&name[0])
		if !testing.expect(t, path != nil) do return
		defer testing.expect(t, os.remove_all(string(path)) == nil)
		fd := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, fd >= 0) do return
		defer testing.expect(t, posix.close(fd) == .OK)
		binding := evs.digest_fields({"inboxproof-room"})
		reader := Ees_Reader{binding = {id = "relay"}, store = {lock = -1, binding = binding, remote = true, operation = .Relay_Verify}}
		host := Ees_Sources{dir = i32(fd), allocator = context.allocator}
		defer if reader.store.lock >= 0 do testing.expect(t, posix.close(posix.FD(reader.store.lock)) == .OK)
		defer delete(reader.store.data, host.allocator)
		if !testing.expect(t, ees_checkpoint_open(&host, &reader, a)) do return

		names := [3]string{relay.BASE_URL, relay.API_KEY, relay.API_SECRET}
		values := [3]evs.Remote_Value{
			{relay.BASE_URL, INBOXPROOF_ORIGIN}, {relay.API_KEY, "fixture-api-key"}, {relay.API_SECRET, "fixture-api-secret"},
		}
		d := evs.Remote_Descriptor{binding = {adapter = .Webhooky, id = "relay", account = "fixture", endpoint = INBOXPROOF_ORIGIN},
			operation = .Relay_Verify, names = names[:], scope = "fixture-scope", frame_authority = "127.0.0.1:8443",
			fetch_uuid = "inboxproof-room-full" if full else "inboxproof-room-one-free"}
		if !testing.expect(t, inboxproof_relay_registration(i32(fd), &d, a)) do return
		seconds := i64(INBOXPROOF_BASE + (600 if full else 0))
		opt := Ees_Relay_Options{descriptor = d, binding = binding, instance = "fixture", base_fd = i32(fd),
			store = &reader.store, test = setup, test_seconds = &seconds}
		driver := ees_relay_driver()
		state: rawptr
		defer if state != nil do testing.expect(t, driver.close(state))
		// A supplied clock alone must never admit an exchange.
		missing_setup := opt
		missing_setup.test = nil
		unexpected, admitted := ees_relay_open(missing_setup, context.allocator)
		if unexpected != nil do testing.expect(t, driver.close(unexpected))
		if !testing.expect(t, !admitted && unexpected == nil) do return
		if !inboxproof_relay_connect(t, opt, context.allocator, &state) do return

		db_path, path_err := strings.concatenate({string(path), "/", string(cstring(&reader.store.key[0])), ".relay"}, a)
		if !testing.expect(t, path_err == nil) do return
		db_name, name_err := strings.clone_to_cstring(db_path, a)
		if !testing.expect(t, name_err == nil) do return
		db: rawptr
		defer if db != nil do testing.expect_value(t, inboxproof_sql_close(db), i32(0))
		if !testing.expect_value(t, inboxproof_sql_open(db_name, &db, 2, nil), i32(0)) do return
		count := i64(100_000 if full else 99_999)
		seed, seed_err := strings.clone_to_cstring(fmt.tprintf(`WITH RECURSIVE seeds(n) AS
			(SELECT 1 UNION ALL SELECT n+1 FROM seeds WHERE n<%d)
			INSERT INTO replay SELECT 'fixture-seed-'||n,printf('%%064d',n),printf('%%064d',n),2000000600 FROM seeds`, count), a)
		if !testing.expect(t, seed_err == nil && inboxproof_sql_exec(db, seed, nil, nil, nil) == 0 &&
			inboxproof_sql_count_is(db, "SELECT count(*) FROM replay WHERE expires=2000000600", count)) {
			return
		}

		request := evs.Remote_Request{state = state, descriptor = d, ticket = {binding = binding, generation = 1, attempt = 1},
			credentials = values[:], allocator = a}
		hello := driver.exchange(driver.user, request)
		if !testing.expect_value(t, hello.result, evs.Remote_Result.Continue) do return
		request.ticket.attempt += 1
		page := driver.exchange(driver.user, request)
		if !testing.expect(t, page.result == .Page && page.ticket == request.ticket && len(page.events) == 1) do return
		if full {
			if !testing.expect_value(t, ees_relay_prepare(state, request, page), Ees_Relay_Prepare.Hold) ||
			   !testing.expect(t, inboxproof_sql_count_is(db, "SELECT count(*) FROM replay WHERE expires=2000000600", count) &&
				inboxproof_sql_count_is(db, "SELECT count(*) FROM pending", 0)) {
				return
			}
			seconds = INBOXPROOF_BASE + 601
		}
		if !testing.expect_value(t, ees_relay_prepare(state, request, page), Ees_Relay_Prepare.Publish) do return
		expected_expiry := cstring("SELECT count(*) FROM replay JOIN pending USING(key) WHERE expires=2000000600 AND batch=0 AND prior=''")
		if full do expected_expiry = "SELECT count(*) FROM replay JOIN pending USING(key) WHERE expires=2000001201 AND batch=0 AND prior=''"
		testing.expect(t, inboxproof_sql_count_is(db, expected_expiry, 1))
		testing.expect(t, inboxproof_sql_count_is(db, "SELECT count(*) FROM pending", 1))
		testing.expect(t, inboxproof_sql_count_is(db, "SELECT count(*) FROM replay", 1 if full else count + 1))
		if !testing.expect(t, driver.close(state)) {
			state = nil
			return
		}
		state = nil

		seconds = INBOXPROOF_BASE + 1202
		if !inboxproof_relay_connect(t, opt, context.allocator, &state) do return
		request.state = state
		request.ticket.predecessor = {1, "wrong"}
		testing.expect_value(t, driver.recover(state, request).result, evs.Remote_Result.Invalid)
		request.ticket.predecessor = {}
		recovered := driver.recover(state, request)
		if !testing.expect(t, recovered.result == .Page && recovered.ticket == request.ticket && len(recovered.events) == 1) do return
		testing.expect_value(t, recovered.token, page.token)
		testing.expect_value(t, recovered.events[0].envelope, page.events[0].envelope)
		testing.expect_value(t, recovered.events[0].route, page.events[0].route)
		testing.expect(t, !ees_relay_recovered_promotion(state) && inboxproof_sql_count_is(db, expected_expiry, 1))
	}

	@(private = "file")
	inboxproof_relay_exact_skew :: proc(t: ^testing.T, root: string, a: mem.Allocator) -> bool {
		path, path_err := strings.concatenate({root, "/original.json"}, a)
		if !testing.expect(t, path_err == nil) do return false
		_, pinned := inboxproof_path(path, a)
		if !testing.expect(t, pinned) do return false
		wire, read_err := os.read_entire_file(path, a)
		if !testing.expect(t, read_err == nil) do return false
		record, status := relay.record_read(wire, nil, a)
		if !testing.expect_value(t, status, relay.Record_Result.Record) do return false
		defer relay.record_destroy(&record)
		reg, reg_err := hook.decode_registration(transmute([]u8)string(INBOXPROOF_REGISTRATION),
			{"fixture", "relay", "fixture-scope"}, a)
		if !testing.expect_value(t, reg_err, hook.Error.None) do return false
		defer hook.registration_wipe(&reg)
		stamp := hook.Record{stamp = INBOXPROOF_BASE + 300}
		credential := relay.Credentials{key = "fixture-api-key", secret = "fixture-api-secret"}
		for offset in ([?]i64{-1, 0, 599, 600, 601}) {
			clock := hook.Clock{INBOXPROOF_BASE + offset, true}
			_, _, evidence, verified := relay.verify(&record, &reg, "127.0.0.1:8443", clock, false, false, credential, a, a)
			fresh := offset >= 0 && offset <= 600
			if !testing.expect_value(t, verified, .Verified if fresh else relay.Verify_Result.Invalid) ||
			   !testing.expect(t, (hook.recheck(&stamp, clock, relay.SKEW, false) == .None) == fresh) {
				return false
			}
			if fresh && !testing.expect_value(t, evidence.stamp, stamp.stamp) do return false
		}
		return true
	}

	@(test)
	inboxproof_relay_exact_expiry :: proc(t: ^testing.T) {
		root := ees_env("NOKO_INBOXPROOF_FIXTURE_ROOT")
		port, read := evs.parse_integer(ees_env("NOKO_INBOXPROOF_FIXTURE_PORT"))
		if !testing.expect(t, read && port > 0 && port <= 65535, "missing inboxproof TLS fixture port") do return
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		a := virtual.arena_allocator(&arena)
		name, valid := inboxproof_path(root, a)
		st: posix.stat_t
		if !testing.expect(t, valid && posix.lstat(name, &st) == .OK && posix.S_ISDIR(st.st_mode) &&
			st.st_uid == posix.geteuid() && u32(transmute(posix._mode_t)st.st_mode) & 0o077 == 0,
			"missing private inboxproof TLS fixture directory") {
			return
		}
		ca, err := strings.concatenate({root, "/ca.pem"}, a)
		if !testing.expect(t, err == nil) do return
		_, pinned := inboxproof_path(ca, a)
		if !testing.expect(t, pinned) do return
		pem, pem_err := os.read_entire_file(ca, a)
		if !testing.expect(t, pem_err == nil) do return
		roots: cert_store.Store
		cert_store.init(&roots, context.allocator)
		defer cert_store.destroy(&roots)
		if !testing.expect(t, cert_store.append_pem(&roots, pem) == nil) do return
		grant := [1]transport.Test_Grant{{host = "relay.test", address = {127, 0, 0, 1}, port = u16(port)}}
		setup := transport.Test_Setup{grants = grant[:], roots = &roots}
		if !inboxproof_relay_exact_skew(t, root, a) do return
		inboxproof_relay_room(t, root, &setup, true)
		inboxproof_relay_room(t, root, &setup, false)
	}
}
