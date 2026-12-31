package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:encoding/hex"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import "core:time"
import auth "../../../../odin/connectors/auth"
import journal "../../../../odin/connectors/intentstore"
import registry "../../../../odin/connectors/registry"
import sa "../../../../odin/connectors/socialauth"
import secret "../../../../odin/connectors/secret"
import soc "../../../../odin/connectors/soceffects"
import transport "../../../../odin/connectors/transport"
import "../../../../odin/connectors/x"
import spec "../../../../odin/connectors/x/spec"

fail :: proc(message: string) -> ! {
	fmt.eprintln(message)
	when journal.RACE_AUDIT {
		if race := active_race_control; race != nil && !race_close_fds(race) {
			fmt.eprintln("close fixture race descriptors")
		}
	}
	os.exit(1)
}

live :: proc(_: rawptr) -> bool {return true}
fixture_now: i64 = 1000
fixture_fault: string
fixture_closed_sink: bool

now :: proc(_: rawptr) -> i64 {return fixture_now}

cut :: proc(_: rawptr, at: soc.Fault, ordinal: u32) -> bool {
	name, _, phase := strings.partition(fixture_fault, "@")
	which, ok := strconv.parse_u64(phase, 10)
	if !ok || which != u64(ordinal) {return true}
	switch at {
	case .Before_Consume: return name != "Before_Consume"
	case .After_Consume: return name != "After_Consume"
	case .After_Action_Claim: return name != "After_Action_Claim"
	case .After_Phase_Claim: return name != "After_Phase_Claim"
	case .Before_Wire: return name != "Before_Wire"
	case .After_Wire: return name != "After_Wire"
	case .Before_Receipt: return name != "Before_Receipt"
	case .After_Receipt: return name != "After_Receipt"
	case .Before_Resolution: return name != "Before_Resolution"
	case .After_Resolution: return name != "After_Resolution"
	}
	return true
}

FIXTURE_OAUTH1 :: "fixture:synthetic-consumer-secret:synthetic-user-token:synthetic-user-secret"

verify :: proc(_: rawptr, expected: sa.Identity, kind: sa.Credential_Kind,
               access: secret.Secret, expires: i64) -> bool {
	if expected.subject != "9" || expected.client != "fixture" {return false}
	switch kind {
	case .Bearer:
		return expected.issuer == "https://api.x.com" && expires == fixture_now + 1000 &&
		       secret.expose(access) == "synthetic-x"
	case .OAuth1:
		return (expected.issuer == "https://api.twitter.com" || expected.issuer == "https://api.x.com") &&
		       expires == 0 && secret.expose(access) == FIXTURE_OAUTH1
	case .Application:
		return expected.issuer == "https://api.x.com" && expires == 0 && secret.expose(access) == "synthetic-x"
	case .Invalid, .Signing_Secret, .App_Secret, .Webhook_Secret:
		return false
	}
	return false
}

// The returned policy borrows rights, targets and roots from the caller.
fixture_account_policy :: proc(account: string, role: sa.Profile, rights: []sa.Right,
                              targets, roots: []string, origin: sa.Origin, kind: sa.Credential_Kind,
                              file_bytes: u64 = 512 * 1024 * 1024) -> sa.Policy {
	scopes := "tweet.read users.read"
	if role == .X_Writer {
		scopes = "bookmark.write dm.write follows.write like.write list.write mute.write tweet.read tweet.write users.read"
	} else if role == .X_App {
		scopes = "tweet.write"
	}
	issuer := "https://api.twitter.com" if origin == .Twitter else "https://api.x.com"
	return sa.Policy{version = 1, profile = role, origin = origin, credential = kind,
		account = account, owner = "local", issuer = issuer, subject = "9", client = "fixture",
		scopes = scopes, rights = rights, targets = targets, roots = roots,
		limits = {request_bytes = 512 * 1024 * 1024, file_bytes = file_bytes,
			response_bytes = 1024 * 1024 * 1024, requests = 5005, seconds = 86400}}
}

setup_account :: proc(env: ^sa.Env, account: string, role: sa.Profile, rights: []sa.Right,
                     targets: []string = {"", "a/b"}, roots: []string = {""},
                     origin: sa.Origin = .X, kind: sa.Credential_Kind = .Bearer,
                     relogin: bool = false, file_bytes: u64 = 512 * 1024 * 1024) {
	policy := fixture_account_policy(account, role, rights, targets, roots, origin, kind, file_bytes)
	if diagnostic := login_fixture_account(env, policy, relogin); diagnostic != "" {fail(diagnostic)}
}

login_fixture_account :: proc(env: ^sa.Env, policy: sa.Policy, relogin: bool,
                              observed: auth.Observed = {}) -> string {
	raw := FIXTURE_OAUTH1 if policy.credential == .OAuth1 else "synthetic-x"
	token, allocated := secret.make_secret(raw)
	if !allocated {return "allocate fixture token"}
	defer secret.destroy(&token)
	expiry := fixture_now + 1000 if policy.credential == .Bearer else 0
	grant := auth.Grant{subject = policy.subject, scopes = policy.scopes, client_id = policy.client,
		access = token, expires_at = expiry}
	if relogin {return relogin_fixture_account(env, policy, grant)}
	_, status := sa.login(env, policy, grant, observed)
	if status != .Ok {return "install fixture login"}
	return ""
}

relogin_fixture_account :: proc(env: ^sa.Env, policy: sa.Policy, grant: auth.Grant) -> string {
	before, seen := sa.observe(env, policy.profile, policy.account)
	defer auth.summary_destroy(&before)
	if seen != .Ok || before.state != .Active || before.login == {} ||
	   before.generation == 0 || before.expires_at <= fixture_now {return "observe active fixture login"}
	expected_policy, encoded := sa.policy_encode(policy, env.catalog)
	if encoded != .Ok {return "encode fixture relogin policy"}
	defer delete(expected_policy)
	if before.policy != expected_policy {return "fixture relogin policy changed"}
	observed := auth.Observed{before.state, before.generation, before.login}

	// The create-only path must conflict even with the same policy.
	_, duplicate := sa.login(env, policy, grant, {})
	if duplicate != .Conflict {return "duplicate fixture provision must conflict"}
	unchanged, checked := sa.observe(env, policy.profile, policy.account)
	defer auth.summary_destroy(&unchanged)
	if checked != .Ok || unchanged != before {return "duplicate fixture provision changed account"}

	generation, status := sa.login(env, policy, grant, observed)
	if status != .Ok || generation == 0 || generation - 1 != observed.generation {
		return "replace observed fixture login"
	}
	after, replaced := sa.observe(env, policy.profile, policy.account)
	defer auth.summary_destroy(&after)
	if replaced != .Ok || after.state != .Active || after.generation != generation ||
	   after.login == {} || after.login == observed.login || after.expires_at != grant.expires_at ||
	   after.subject != before.subject || after.scopes != before.scopes ||
	   after.policy != expected_policy {return "verify replaced fixture login"}

	_, stale := sa.login(env, policy, grant, observed)
	if stale != .Conflict {return "stale fixture observation must conflict"}
	current, reopened := sa.observe(env, policy.profile, policy.account)
	defer auth.summary_destroy(&current)
	if reopened != .Ok || current != after {return "stale fixture observation changed account"}
	return ""
}

fixture_stream_sink :: proc(_: rawptr, selected: string) -> bool {
	if fixture_closed_sink {return false}
	fmt.println(selected)
	return true
}

fixture_write_output :: proc(fd: posix.FD, payload: []u8) -> bool {
	if len(payload) == 0 {return true}
	if !journal.write_all(fd, payload) {return false}
	// A terminal LF already delimits the payload. Preserve every supplied byte.
	return payload[len(payload)-1] == '\n' || journal.write_all(fd, {'\n'})
}

fixture_input :: proc(limit: int, a: mem.Allocator) -> []u8 {
	if os.get_env("NOKO_X_DRIVER_STDIN", a) != "1" {return nil}
	buffer, allocated := make([]u8, limit + 1, a)
	if allocated != nil {fail("fixture stdin allocation")}
	total := 0
	for total < len(buffer) {
		n, status := os.read(os.stdin, buffer[total:])
		total += n
		if status == .EOF || (n == 0 && status == nil) {break}
		if status != nil {fail("fixture stdin read")}
	}
	if total > limit {fail("fixture stdin size")}
	return buffer[:total]
}

main :: proc() {
	if len(os.args) < 5 {fail("expected private fixture directory, CA, port and verb")}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	clock := os.get_env("NOKO_X_DRIVER_NOW", a)
	if clock != "" {
		value, valid := strconv.parse_i64(clock, 10)
		if !valid || value < 0 || value > max(i64) - 1000 {fail("fixture clock")}
		fixture_now = value
	}
	fixture_fault = os.get_env("NOKO_X_DRIVER_CUT", a)
	fixture_closed_sink = os.get_env("NOKO_X_DRIVER_CLOSED_SINK", a) == "1"
	race_inspection := journal.RACE_AUDIT && os.args[4] == "inspect-race-journal"
	race_drop_right := journal.RACE_AUDIT && os.args[4] == "drop-race-create-post-right"
	when journal.RACE_AUDIT {
		race: Race_Control
		// lifetime: main owns the capability through cleanup or process exit.
		active_race_control = &race
		if !race_read_control(&race, race_inspection || race_drop_right) {fail("fixture race capability")}
		// Register before the directory and invocation resources so their
		// cleanup and any transport joins precede the seal.
		defer race_finish(&race)
		if race_drop_right && (len(os.args) != 5 || posix.getenv("NOKO_X_DRIVER_STDIN") != nil ||
		   posix.getenv("NOKO_X_RACE_NONCE") != nil || posix.getenv("NOKO_X_RACE_PARTIAL") != nil) {
			fail("expected only the fixture race directory pin")
		}
	}
	stream_file_policy := os.args[4] == "provision-stream-file"
	install := os.args[4] == "setup" || os.args[4] == "provision" || stream_file_policy
	relogin := os.args[4] == "relogin-stale-fixture"
	initialize_journal := os.args[4] == "init-writer-journal"
	saved := os.args[4] == "saved"
	local := os.args[4] == "digest-fixture"
	observation := os.args[4] == "observe-reader"
	writer_graphql := os.args[4] == "writer-graphql"
	attached_inspection := ATTACHED_JOURNAL_FIXTURE && os.args[4] == "inspect-attached-journal"
	attached_login := ATTACHED_JOURNAL_FIXTURE && os.args[4] == "observe-attached-logins"
	attached_apply := ATTACHED_JOURNAL_FIXTURE && os.args[4] == "record-attached-cut"
	command: x.Command
	reader: x.Reader_Invocation
	legacy_read := os.args[4] == "graphql" || os.args[4] == "sdk-query" || os.args[4] == "stream"
	input := nil if race_inspection || race_drop_right else fixture_input(x.READER_SDK_BYTES if legacy_read else spec.MAX_LOCAL_INPUT, a)
	if !install && !relogin && !initialize_journal && !saved && !local && !observation &&
	   !attached_inspection && !attached_login && !race_inspection && !race_drop_right {
		parsed: bool
		if legacy_read {
			reader, parsed = x.reader_parse(os.args[4:], input, a)
			command = reader.command
		} else if writer_graphql {
			if len(os.args) < 7 || input != nil {fail("expected fixture GraphQL document and canonical grant envelope")}
			command, parsed = x.parse_input(os.args[6:], nil, a)
			operand, lowered := x.lower_write(os.args[5], a)
			parsed = parsed && lowered && command.id == operand.id
			if command.verb != .Status {
				operand.correlation, operand.timeout_ms = command.operands.correlation, command.operands.timeout_ms
				command.operands = operand
			}
		} else {
			first := 5 if attached_apply else 4
			command, parsed = x.parse_input(os.args[first:], input, a)
		}
		if !parsed {
			when journal.RACE_AUDIT {
				if race.fds[.Event] != 0 {fail("fixture race command")}
			}
			fmt.println(2, "Invalid", 0, false)
			return
		}
	}
	path, path_error := strings.clone_to_cstring(os.args[1], a)
	if path_error != nil {fail("fixture path")}
	port, port_ok := strconv.parse_u64(os.args[3], 10)
	if !port_ok || port == 0 || port > u64(max(u16)) {fail("fixture port")}
	path_dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if path_dir < 0 {fail("fixture directory")}
	defer if posix.close(path_dir) != .OK {fail("close fixture directory")}
	dir := path_dir
	when journal.RACE_AUDIT {
		if pin := race.fds[.Directory]; pin != 0 {
			if !race_pin_matches(pin, path_dir) {fail("fixture race directory pin")}
			// Borrow the recorded descriptor through the invocation. Race_Control owns its close.
			dir = pin
		}
		if race_inspection {
			race_inspect(dir, os.args[5:], a)
			return
		}
		if race.fds[.Event] != 0 {
			if attached_apply || writer_graphql || command.id != .create_post ||
			   (command.verb != .Apply && command.verb != .Status) ||
			   command.reconcile || command.operands.attachments != nil {
				fail("fixture race writer command")
			}
			if race.hold != .None && (command.verb != .Apply ||
			   !race_prepare_pipes(race.fds[.Ready], race.fds[.Release])) {
				fail("fixture race control pipes")
			}
			if !race_map(&race.mapping, race.fds[.Event], race.fds[.Ticket], dir) {
				fail("fixture race mappings")
			}
		}
	}
	when ATTACHED_JOURNAL_FIXTURE {
		if attached_inspection {
			attached_inspect(dir, os.args[5:], a)
			return
		}
	}
	if initialize_journal {
		if len(os.args) != 5 || input != nil {fail("expected no writer journal operands")}
		// Prepare only the private journal key, without an account or operation.
		key: soc.Digest
		defer mem.zero_explicit(&key, size_of(key))
		if !x.open_key(dir, true, &key) {fail("initialize fixture journal key")}
		return
	}
	if local {
		digest_fixture(x.File_Root{os.args[1], dir}, os.args[5:], input, a)
		return
	}
	account_path, joined := strings.concatenate({os.args[1], "/credentials"}, a)
	if joined != nil {fail("join fixture credentials path")}
	store, st := auth.open(account_path, install)
	if st != .Ok {fail("fixture credential store")}
	defer auth.close(&store)
	deadline := time.tick_add(time.tick_now(), 10*time.Second)
	env := sa.Env{store = &store, owner = "local", catalog = x.account_catalog, scopes_allow = x.account_scopes_allow,
		now = now, gate = {live = live, active = live, deadline = deadline}, provider = {verify = verify}}
	when journal.RACE_AUDIT {
		if race_drop_right {
			if diagnostic := race_drop_create_post_right(&env, dir, path_dir); diagnostic != "" {
				fail(diagnostic)
			}
			return
		}
	}
	when ATTACHED_JOURNAL_FIXTURE {
		if attached_login {
			if len(os.args) != 5 || input != nil {fail("attached login operands")}
			attached_login_ids(&env, a)
			return
		}
	}
	if stream_file_policy {
		if len(os.args) != 7 || input != nil || !spec.absolute_input_path(os.args[6]) {
			fail("expected synthetic stream account and absolute sink root")
		}
		setup_account(&env, os.args[5], .X_Reader, {{sa.Operation(spec.ID.stream_sample), "stream.sample"}},
			{""}, {"", os.args[6]}, file_bytes = 1024 * 1024 * 1024)
		return
	}
	if relogin {
		if len(os.args) != 5 || input != nil {fail("expected no stale-login fixture operands")}
		setup_account(&env, "xw", .X_Writer, {{sa.Operation(spec.ID.create_post), "create_post"}},
			{""}, {""}, relogin = true)
		return
	}
	if observation {
		if len(os.args) != 6 {fail("expected fixture observation alias")}
		record, observed := sa.observe(&env, .X_Reader, os.args[5])
		defer auth.summary_destroy(&record)
		if observed != .Ok {fail("observe synthetic login")}
		login := ([16]u8)(record.login)
		variant, encoded := hex.encode(login[:], a)
		if encoded != nil {fail("encode login observation")}
		fmt.println(u8(record.state), record.generation, string(variant))
		return
	}
	if os.args[4] == "provision" {
		// Explicit numeric IDs and names come from the frozen acceptance cases.
		// Never consult discovery or infer a broader grant from the command.
		if len(os.args) < 10 {fail("fixture provision arguments")}
		role: sa.Profile
		origin: sa.Origin = .X
		kind: sa.Credential_Kind = .Bearer
		switch os.args[6] {
		case "reader": role = .X_Reader
		case "writer": role = .X_Writer
		case "writer-twitter": role, origin, kind = .X_Writer, .Twitter, .OAuth1
		case "writer-x-oauth1": role, kind = .X_Writer, .OAuth1
		case "legacy-upload": role, origin, kind = .X_Writer, .X_Legacy_Upload, .OAuth1
		case "legacy-status": role, origin, kind = .X_Reader, .X_Legacy_Upload, .OAuth1
		case "application": role, kind = .X_App, .Application
		case: fail("fixture role")
		}
		targets, target_error := strings.split(os.args[7], ",", a)
		roots, root_error := strings.split(os.args[8], ",", a)
		if target_error != nil || root_error != nil {fail("fixture policy scope")}
		rights, allocated := make([]sa.Right, len(os.args) - 9, a)
		if allocated != nil {fail("fixture rights")}
		for text, i in os.args[9:] {
			number, _, name := strings.partition(text, ":")
			id, valid := strconv.parse_u64(number, 10)
			if !valid || id == 0 || id > 65535 || name == "" {fail("fixture right")}
			rights[i] = {sa.Operation(id), name}
		}
		slice.sort_by(rights, proc(left, right: sa.Right) -> bool {return left.name < right.name})
		setup_account(&env, os.args[5], role, rights, targets, roots, origin, kind)
		return
	}
	if os.args[4] == "setup" {
		if _, found := registry.find("x"); !found {
			if !registry.register_x_family() {fail("register fixture discovery")}
		}
		family, found := registry.find("x")
		if !found || family.social == nil {fail("read native discovery")}
		for row in family.social.operations {
			if row.name == "account_me" && row.id != "noko.connector.x.account_me" {fail("X discovery ID")}
			if row.name == "lists.get" {fail("unapproved list read advertised")}
		}
		setup_account(&env, "xr", .X_Reader, {{sa.Operation(spec.ID.account_me), "account_me"},
			{sa.Operation(spec.ID.following_timeline), "following_timeline"}, {sa.Operation(spec.ID.stream_sample), "stream.sample"}})
		setup_account(&env, "xw", .X_Writer, {{sa.Operation(spec.ID.create_post), "create_post"},
			{sa.Operation(spec.ID.delete_list), "delete_list"}, {sa.Operation(spec.ID.follow_list), "follow_list"}})
		return
	}
	ca, error := os.read_entire_file(os.args[2], a)
	if error != nil {fail("fixture CA")}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	if cert_store.append_pem(&roots, ca) != nil {fail("parse fixture CA")}
	grants := [3]transport.Test_Grant{
		{host = "api.x.com", address = {127, 0, 0, 1}, port = u16(port)},
		{host = "api.twitter.com", address = {127, 0, 0, 1}, port = u16(port)},
		{host = "upload.twitter.com", address = {127, 0, 0, 1}, port = u16(port)},
	}
	setup := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	key: soc.Digest
	defer mem.zero_explicit(&key, size_of(key))
	if !saved && command.verb != .Read && !x.open_key(dir, command.verb == .Plan, &key) {fail("fixture journal key")}
	host := x.Environment{account = &env, origin = command.origin, credential = command.credential,
		effects = {dir = dir, key = &key, test_transport = &setup, deadline = deadline, live = live, wall_seconds = now, fault = cut}}
	when ATTACHED_JOURNAL_FIXTURE {
		if attached_apply {
			if command.id != .create_post || command.verb != .Apply || command.reconcile ||
			   command.operands.attachments == nil || fixture_fault == "" {fail("attached cut operands")}
			attached_cut_dir = dir
			host.effects.fault = attached_cut
		}
	}
	when journal.RACE_AUDIT {
		if race.mapping.area != nil {race_install_callbacks(&race.mapping, &setup)}
		if race.hold != .None {
			race.deadline = deadline
			#partial switch race.hold {
			case .None:
			case .Before_Consume, .After_Consume, .After_Action_Claim, .After_Phase_Claim, .Before_Wire, .After_Receipt:
				host.effects.user, host.effects.fault = &race, race_phase_cut
			case:
				journal.race_set_barrier(race_journal_barrier, &race)
			}
		}
	}
	if saved {
		run_saved(&host, os.args[5:], a)
		return
	}
	invocation := x.Invocation{
		related = command.related, files = {read = command.read_grants, create = command.create_grants},
		deadline = deadline,
	}
	root := x.File_Root{os.args[1], dir}
	if len(command.read_grants) != 0 || len(command.create_grants) != 0 {
		invocation.files.roots = slice.from_ptr(&root, 1)
	}
	if len(command.related) != 0 || len(invocation.files.roots) != 0 {host.invocation = &invocation}
	if spec.get(command.id).effect == .Stream {
		code, result := x.stream(&host, command, nil, fixture_stream_sink, context.allocator)
		fmt.println(code, result.count, result.reason)
		return
	}
	output: [32768]u8
	code: int
	result: soc.Outcome
	if legacy_read {
		code, result = x.reader_execute_invocation(&host, reader, output[:], context.allocator)
	} else {
		code, result = x.execute(&host, command, output[:], context.allocator)
	}
	when journal.RACE_AUDIT {
		if race.hold != .None && !race.released {fail("fixture race checkpoint not reached")}
	}
	fmt.println(code, result.category, result.confirmed, result.durable)
	if command.verb == .Read {
		if result.written > 0 {fmt.println(string(output[:result.written]))}
	} else if !fixture_write_output(posix.STDOUT_FILENO, output[:result.written]) {
		fail("fixture stdout write")
	}
}

@(test)
x_fixture_write_output_preserves_frames :: proc(t: ^testing.T) {
	cases := [?]struct{payload, expected: string}{
		{"{\"intent\":1}\n", "{\"intent\":1}\n"},
		{"{}", "{}\n"},
		{"{\"intent\":1}\n{\"operation\":2}\n", "{\"intent\":1}\n{\"operation\":2}\n"},
		{"{}\n\n{}", "{}\n\n{}\n"},
		{"{}\n\n", "{}\n\n"},
		{"", ""},
	}
	for example in cases {
		reader, writer, opened := os.pipe()
		if !testing.expect(t, opened == nil) {return}
		defer testing.expect(t, os.close(reader) == nil)
		written := fixture_write_output(posix.FD(os.fd(writer)), transmute([]u8)example.payload)
		closed := os.close(writer)
		if !testing.expect(t, written && closed == nil) {return}
		observed: [64]u8
		n, status := os.read_full(reader, observed[:])
		testing.expect(t, status == .EOF)
		testing.expect_value(t, string(observed[:n]), example.expected)
	}
}

@(test)
x_fixture_write_output_reports_failed_write :: proc(t: ^testing.T) {
	// An invalid descriptor guarantees a write error without raising SIGPIPE.
	testing.expect(t, !fixture_write_output(-1, {'{', '}'}))
	testing.expect(t, !fixture_write_output(-1, {'{', '}', '\n'}))
	testing.expect(t, fixture_write_output(-1, nil))
}
