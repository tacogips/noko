#+test
#+build darwin
package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import tr "../../connectors/transport"
import relay "../../connectors/webhooky"
import evs "../../eventsserve"

@(private = "file")
RELAY_FIXTURE_ORIGIN :: "https://relay.test"
@(private = "file")
RELAY_FIXTURE_NAMES := [3]string{relay.BASE_URL, relay.API_KEY, relay.API_SECRET}
@(private = "file")
RELAY_FIXTURE_VALUES := [3]evs.Remote_Value{
	{relay.BASE_URL, RELAY_FIXTURE_ORIGIN}, {relay.API_KEY, "fixture-api-key"}, {relay.API_SECRET, "fixture-api-secret"},
}

@(private = "file")
Relay_Fixture :: struct {
	path: [1024]u8,
	roots: cert_store.Store,
	grant: [1]tr.Test_Grant,
	setup: tr.Test_Setup,
	reader: Ees_Reader,
	host: Ees_Sources,
	base: i32,
	a: mem.Allocator,
	arena: virtual.Arena,
}

@(private = "file")
relay_fixture_descriptor :: proc(uuid: string, op := evs.Remote_Operation.Relay_Stream) -> evs.Remote_Descriptor {
	d := evs.Remote_Descriptor{
		binding = {adapter = .Webhooky, id = "relay", account = "fixture", endpoint = RELAY_FIXTURE_ORIGIN},
		operation = op,
		names = RELAY_FIXTURE_NAMES[:],
		fetch_uuid = uuid,
	}
	if op == .Relay_Verify {
		d.scope, d.frame_authority = "fixture-scope", "127.0.0.1:8443"
	}
	return d
}

@(private = "file")
relay_fixture_start :: proc(t: ^testing.T, f: ^Relay_Fixture) -> bool {
	f.base, f.reader.store.lock = -1, -1
	f.a = context.allocator
	cert_store.init(&f.roots, f.a)
	if virtual.arena_init_growing(&f.arena) != nil do return false
	var: [1024]u8
	root := os.get_env(var[:], "NOKO_RELAY_FIXTURE_ROOT")
	if !testing.expect(t, root != "", "start tests/eventrelay/loopback.py with the native test command") do return false
	port := evs.parse_integer(os.get_env(var[:], "NOKO_RELAY_FIXTURE_PORT")) or_return
	if !testing.expect(t, port > 0 && port <= 65535) do return false
	ca := os.get_env(var[:], "NOKO_RELAY_FIXTURE_CA")
	pem, err := os.read_entire_file(ca, f.a)
	if !testing.expect(t, err == nil) do return false
	defer delete(pem, f.a)
	if !testing.expect(t, cert_store.append_pem(&f.roots, pem) == nil) do return false
	f.grant[0] = {host = "relay.test", address = {127, 0, 0, 1}, port = u16(port)}
	f.setup = {grants = f.grant[:], roots = &f.roots}
	if len(root)+len("/owner.XXXXXX") >= len(f.path) do return false
	n := copy(f.path[:], root)
	copy(f.path[n:], "/owner.XXXXXX")
	if posix.mkdtemp(&f.path[0]) == nil {
		f.path = {}
		return false
	}
	f.base = i32(posix.open(cstring(&f.path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if f.base < 0 do return false
	f.reader.binding = {id = "relay"}
	f.reader.store.binding = evs.digest_fields({"relay-fixture-owner"})
	f.host = {dir = f.base, allocator = f.a}
	return ees_checkpoint_open(&f.host, &f.reader, virtual.arena_allocator(&f.arena))
}

@(private = "file")
relay_fixture_stop :: proc(f: ^Relay_Fixture) {
	delete(f.reader.store.data, f.a)
	if f.reader.store.lock >= 0 do _ = posix.close(posix.FD(f.reader.store.lock))
	if f.base >= 0 do _ = posix.close(posix.FD(f.base))
	if f.path[0] != 0 do _ = os.remove_all(string(cstring(&f.path[0])))
	cert_store.destroy(&f.roots)
	virtual.arena_destroy(&f.arena)
}

@(private = "file")
relay_fixture_registration :: proc(t: ^testing.T, f: ^Relay_Fixture, d: ^evs.Remote_Descriptor,
                                    profile: string) -> bool {
	registration := fmt.tprintf(`{{"instance":"fixture","source":"relay","scope":"fixture-scope","kind":"hook","profile":"%s","key":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="}}`, profile)
	digest := evs.digest_text(evs.digest_bytes(transmute([]u8)registration))
	hex := evs.digest_text(ees_relay_registration_id("fixture", d^))
	hash, err := strings.clone(string(digest[:]), virtual.arena_allocator(&f.arena))
	if err != nil do return false
	d.registration_sha256 = hash
	if posix.mkdirat(posix.FD(f.base), "registrations", {.IRUSR, .IWUSR, .IXUSR}) != .OK &&
	   posix.errno() != .EEXIST {return false}
	directory := posix.openat(posix.FD(f.base), "registrations", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if directory < 0 do return false
	leaf: [65]u8
	copy(leaf[:], hex[:])
	fd := posix.openat(directory, cstring(&leaf[0]), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	ok := false
	if fd >= 0 {
		wrote := rd_write(i32(fd), transmute([]u8)registration)
		ok = posix.close(fd) == .OK && wrote
	}
	return testing.expect(t, posix.close(directory) == .OK && ok)
}

@(private = "file")
relay_fixture_options :: proc(f: ^Relay_Fixture, d: evs.Remote_Descriptor) -> Ees_Relay_Options {
	return {
		binding = f.reader.store.binding, descriptor = d, instance = "fixture", base_fd = f.base,
		store = &f.reader.store, test = &f.setup,
	}
}

@(private = "file")
relay_fixture_request :: proc(f: ^Relay_Fixture, state: rawptr, d: evs.Remote_Descriptor) -> evs.Remote_Request {
	return {
		state = state, descriptor = d, ticket = {binding = f.reader.store.binding, generation = 1, attempt = 1},
		credentials = RELAY_FIXTURE_VALUES[:], allocator = virtual.arena_allocator(&f.arena),
	}
}

@(private = "file")
relay_fixture_exchange :: proc(driver: Ees_Remote_Driver, request: ^evs.Remote_Request) -> evs.Remote_Observation {
	request.ticket.attempt += 1
	return driver.exchange(driver.user, request^)
}

@(test)
event_relay_descriptor_gate :: proc(t: ^testing.T) {
	a := context.allocator
	source_wire := `{"network":true,"fetch_uuid":"fixture"}`
	doc, parsed := evs.parse(transmute([]u8)source_wire, a)
	if !testing.expect(t, parsed) do return
	defer evs.destroy(&doc)
	stream := relay_fixture_descriptor("fixture")
	testing.expect(t, ees_relay_descriptor(&doc, 0, stream))
	invalid := stream
	invalid.frame_authority = "127.0.0.1:8443"
	testing.expect(t, !ees_relay_descriptor(&doc, 0, invalid))
	verify := relay_fixture_descriptor("fixture", .Relay_Verify)
	verify.registration_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	for host in ([]string{"", "relay.test:8443", "256.0.0.1:8443", "127.0.0.1:0", "127.0.0.1:65536", "127.00.0.1:8443"}) {
		verify.frame_authority = host
		testing.expect(t, !ees_relay_descriptor(&doc, 0, verify))
	}
	verify.frame_authority = "127.0.0.1:8443"
	testing.expect(t, ees_relay_descriptor(&doc, 0, verify))
	for source in ([]string{
		`{"fetch_uuid":"fixture"}`,
		`{"network":true,"fetch_uuid":"fixture","fetchUuid":"fixture"}`,
		`{"network":true,"fetch_uuid":"fixture","env":null}`,
		`{"network":true,"fetch_uuid":"fixture","env":[]}`,
		`{"network":true,"fetch_uuid":"fixture","plugin":"other","hook":"relay"}`,
	}) {
		cfg, valid := evs.parse(transmute([]u8)source, a)
		if !testing.expect(t, valid) do return
		testing.expect(t, !ees_relay_descriptor(&cfg, 0, stream))
		evs.destroy(&cfg)
	}
}

@(test)
event_relay_tls_stream :: proc(t: ^testing.T) {
	f: Relay_Fixture
	started := relay_fixture_start(t, &f)
	defer relay_fixture_stop(&f)
	if !testing.expect(t, started) do return
	d := relay_fixture_descriptor("stock")
	d.binding.include_fetched = true
	state, opened := ees_relay_open(relay_fixture_options(&f, d), f.a)
	if !testing.expect(t, opened) do return
	driver := ees_relay_driver()
	defer testing.expect(t, driver.close(state))
	r := relay_fixture_request(&f, state, d)
	next := 0
	disconnects := 0
	last_token: string
	overlap := false
	for _ in 0..<125 {
		out := relay_fixture_exchange(driver, &r)
		testing.expect_value(t, out.ticket, r.ticket)
		#partial switch out.result {
		case .Page:
			if !testing.expect_value(t, len(out.events), 1) do return
			if !testing.expect_value(t, ees_relay_prepare(state, r, out), Ees_Relay_Prepare.Publish) do return
			record := out.events[0]
			testing.expect_value(t, record.route, evs.Remote_Route{})
			if disconnects > 0 && !overlap {
				testing.expect_value(t, out.token, last_token)
				overlap = true
				continue
			}
			testing.expect(t, strings.contains(record.envelope, fmt.tprintf(`"n":%d}`, next)))
			if next == 0 {
				testing.expect(t, strings.contains(record.envelope, `"m":"あ"`))
				testing.expect(t, strings.contains(record.envelope, "9007199254740993"))
			}
			last_token = out.token
			r.ticket.predecessor = {r.ticket.predecessor.batch+1, out.token}
			next += 1
		case .Continue:
		case .Transient:
			disconnects += 1
			testing.expect_value(t, out.delay_ms, 500)
			testing.expect(t, strings.contains(ees_relay_notice(state), "gap"))
		case .Denied:
			testing.expect_value(t, next, 100)
			testing.expect_value(t, disconnects, 1)
			testing.expect(t, overlap)
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Denied)
			return
		case:
			testing.expect(t, false, "unexpected stream result")
			return
		}
	}
	testing.expect(t, false, "policy close did not terminate the stream")
}

@(test)
event_relay_tls_limits_and_cancel :: proc(t: ^testing.T) {
	f: Relay_Fixture
	started := relay_fixture_start(t, &f)
	defer relay_fixture_stop(&f)
	if !testing.expect(t, started) do return
	driver := ees_relay_driver()
	for uuid in ([]string{
		"bounds", "cancel", "deadline", "auth-denied", "bad-accept",
		"masked", "reserved", "continuation", "invalid-utf8", "nonminimal", "clean-close",
	}) {
		d := relay_fixture_descriptor(uuid)
		force_deadline := false
		options := relay_fixture_options(&f, d)
		options.test_deadline = &force_deadline
		state, opened := ees_relay_open(options, f.a)
		if !testing.expect(t, opened) do return
		r := relay_fixture_request(&f, state, d)
		defer testing.expect(t, driver.close(state))
		first := relay_fixture_exchange(driver, &r)
		switch uuid {
		case "bounds":
			testing.expect_value(t, first.result, evs.Remote_Result.Continue)
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Continue)
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Invalid)
		case "cancel":
			testing.expect_value(t, first.result, evs.Remote_Result.Continue)
			r.cancelled = proc(_: rawptr) -> bool {return true}
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Denied)
		case "deadline":
			testing.expect_value(t, first.result, evs.Remote_Result.Continue)
			force_deadline = true
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Continue)
			force_deadline = false
			testing.expect(t, strings.contains(ees_relay_notice(state), "deadline"))
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Continue)
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Page)
		case "auth-denied":
			testing.expect_value(t, first.result, evs.Remote_Result.Denied)
		case "bad-accept":
			testing.expect_value(t, first.result, evs.Remote_Result.Invalid)
		case "clean-close":
			testing.expect_value(t, first.result, evs.Remote_Result.Continue)
			next := relay_fixture_exchange(driver, &r)
			testing.expect_value(t, next.result, evs.Remote_Result.Continue)
			testing.expect_value(t, next.delay_ms, 0)
			testing.expect(t, strings.contains(ees_relay_notice(state), "closed"))
		case:
			testing.expect_value(t, first.result, evs.Remote_Result.Continue)
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Invalid)
			testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Denied)
		}
	}
}

@(test)
event_relay_signed_open_pins_registration :: proc(t: ^testing.T) {
	f: Relay_Fixture
	started := relay_fixture_start(t, &f)
	defer relay_fixture_stop(&f)
	if !testing.expect(t, started) do return
	driver := ees_relay_driver()
	d := relay_fixture_descriptor("registration-control", .Relay_Verify)
	wrong_scope := d
	wrong_scope.scope = "other-scope"
	// Install the correctly hashed fixture bytes at the alternate address.
	// The registration body still names fixture-scope.
	if !relay_fixture_registration(t, &f, &wrong_scope, "svix-v1") do return
	if !relay_fixture_registration(t, &f, &d, "svix-v1") do return
	wrong_hash := d
	wrong_hash.registration_sha256 = "0000000000000000000000000000000000000000000000000000000000000000"
	for invalid in ([?]evs.Remote_Descriptor{wrong_scope, wrong_hash}) {
		state, opened := ees_relay_open(relay_fixture_options(&f, invalid), f.a)
		if state != nil do testing.expect(t, driver.close(state))
		if !testing.expect(t, !opened && state == nil) do return
	}

	opt := relay_fixture_options(&f, d)
	state, opened := ees_relay_open(opt, f.a)
	if !testing.expect(t, opened) do return
	defer testing.expect(t, driver.close(state))
	testing.expect(t, driver.current(state))

	base := posix.FD(f.base)
	if !testing.expect(t, posix.renameat(base, "registrations", base, "original-registrations") == .OK) do return
	if !testing.expect(t, posix.symlinkat("original-registrations", base, "registrations") == .OK) do return
	testing.expect(t, !driver.current(state))
	r := relay_fixture_request(&f, state, d)
	testing.expect_value(t, driver.recover(state, r).result, evs.Remote_Result.Invalid)
	reopened, admitted := ees_relay_open(opt, f.a)
	if reopened != nil do testing.expect(t, driver.close(reopened))
	testing.expect(t, !admitted && reopened == nil)
}

@(test)
event_relay_signed_reopen :: proc(t: ^testing.T) {
	for profile in ([]string{"svix-v1", "timestamp-body-v1"}) {
		f: Relay_Fixture
		started := relay_fixture_start(t, &f)
		defer relay_fixture_stop(&f)
		if !testing.expect(t, started) do return
		d := relay_fixture_descriptor(profile, .Relay_Verify)
		if !relay_fixture_registration(t, &f, &d, profile) do return
		opt := relay_fixture_options(&f, d)
		driver := ees_relay_driver()
		state, opened := ees_relay_open(opt, f.a)
		if !testing.expect(t, opened) do return
		defer if state != nil {testing.expect(t, driver.close(state))}
		r := relay_fixture_request(&f, state, d)
		testing.expect_value(t, driver.recover(state, r).result, evs.Remote_Result.Idle)
		testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Continue)
		out := relay_fixture_exchange(driver, &r)
		if !testing.expect_value(t, out.result, evs.Remote_Result.Page) do return
		when ODIN_TEST {
			if profile == "svix-v1" {
				if !testing.expect(t, ees_relay_test_seed_quota(state, false)) do return
				testing.expect_value(t, ees_relay_prepare(state, r, out), Ees_Relay_Prepare.Hold)
				testing.expect(t, ees_relay_test_replay_count_is(state, 100_000))
				testing.expect_value(t, driver.recover(state, r).result, evs.Remote_Result.Idle)
				if !testing.expect(t, ees_relay_test_seed_quota(state, true)) do return
			}
		}
		testing.expect_value(t, ees_relay_prepare(state, r, out), Ees_Relay_Prepare.Publish)
		testing.expect(t, driver.close(state))
		state = nil

		changed_authority := opt
		changed_authority.descriptor.frame_authority = "127.0.0.1:8444"
		if !relay_fixture_registration(t, &f, &changed_authority.descriptor, profile) do return
		changed_authority.binding = evs.digest_fields({"changed-authority-owner"})
		f.reader.store.binding = changed_authority.binding
		unexpected, admitted := ees_relay_open(changed_authority, f.a)
		if unexpected != nil do _ = driver.close(unexpected)
		f.reader.store.binding = opt.binding
		if !testing.expect(t, !admitted && unexpected == nil) do return

		state, opened = ees_relay_open(opt, f.a)
		if !testing.expect(t, opened) do return
		r.state = state
		recovered := driver.recover(state, r)
		if !testing.expect_value(t, recovered.result, evs.Remote_Result.Page) do return
		testing.expect_value(t, recovered.token, out.token)
		testing.expect_value(t, recovered.events[0].envelope, out.events[0].envelope)
		testing.expect(t, !driver.settled(state, {1, "wrong-position"}))
		r.ticket.predecessor = {1, recovered.token}
		// Write the owner's remote position before clearing the matching handoff.
		f.reader.store.remote, f.reader.store.operation = true, .Relay_Verify
		fingerprint := evs.digest_text(evs.digest_fields({"fixture-credentials"}))
		cp := Ees_Checkpoint{remote_position = r.ticket.predecessor, credentials = string(fingerprint[:])}
		if !testing.expect(t, ees_checkpoint_save(&f.host, &f.reader.store, cp, r.allocator)) do return
		loaded, valid := ees_checkpoint(&f.reader.store, r.allocator)
		if !testing.expect(t, valid) do return
		testing.expect_value(t, loaded.remote_position, r.ticket.predecessor)
		testing.expect(t, driver.close(state))
		state = nil

		opt.existing_position = true
		state, opened = ees_relay_open(opt, f.a)
		if !testing.expect(t, opened) do return
		r.state = state
		testing.expect_value(t, driver.recover(state, r).result, evs.Remote_Result.Idle)
		testing.expect(t, ees_relay_recovered_promotion(state))
		testing.expect(t, driver.settled(state, r.ticket.predecessor))
		testing.expect_value(t, driver.recover(state, r).result, evs.Remote_Result.Idle)
		testing.expect(t, !ees_relay_recovered_promotion(state))
		testing.expect_value(t, relay_fixture_exchange(driver, &r).result, evs.Remote_Result.Continue)
		replay := relay_fixture_exchange(driver, &r)
		testing.expect_value(t, ees_relay_prepare(state, r, replay), Ees_Relay_Prepare.Duplicate)
		changed := relay_fixture_exchange(driver, &r)
		if profile == "svix-v1" {
			testing.expect_value(t, changed.result, evs.Remote_Result.Page)
			testing.expect_value(t, ees_relay_prepare(state, r, changed), Ees_Relay_Prepare.Denied)
		} else {
			testing.expect_value(t, changed.result, evs.Remote_Result.Invalid)
		}
		// A colliding Svix ID or wrong original Host must leave no new key.
		when ODIN_TEST {testing.expect(t, ees_relay_test_replay_count_is(state, 1))}
	}
}
