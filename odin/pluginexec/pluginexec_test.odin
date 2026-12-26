#+test
package pluginexec

import "base:runtime"
import "core:mem"
import "core:crypto/ed25519"
import "core:strings"
import "core:testing"
import reg "../pluginregistry"

@(private = "file")
ADMITTED :: Launch_Facts {
	manifest_digest_ok = true,
	manifest_id_ok     = true,
	binary_ok          = true,
	tiered             = true,
	tier               = .Write,
	required           = .Write,
}

@(test)
launch_refuses_each_failed_fact :: proc(t: ^testing.T) {
	testing.expect_value(t, decide_launch(ADMITTED), Launch_Refusal.None)
	f := ADMITTED
	f.denied = true
	testing.expect_value(t, decide_launch(f), Launch_Refusal.Denied)
	f = ADMITTED
	f.disabled = true
	testing.expect_value(t, decide_launch(f), Launch_Refusal.Disabled)
	f = ADMITTED
	f.manifest_digest_ok = false
	testing.expect_value(t, decide_launch(f), Launch_Refusal.Manifest_Drift)
	f = ADMITTED
	f.binary_ok = false
	testing.expect_value(t, decide_launch(f), Launch_Refusal.Binary_Drift)
	f = ADMITTED
	f.required = .Emit
	testing.expect_value(t, decide_launch(f), Launch_Refusal.Under_Tier)
	f = ADMITTED
	f.ambiguous = true
	testing.expect_value(t, decide_launch(f), Launch_Refusal.Ambiguous)
	f = ADMITTED
	f.manifest_id_ok = false
	testing.expect_value(t, decide_launch(f), Launch_Refusal.Identity_Drift)
	f = ADMITTED
	f.tiered = false
	testing.expect_value(t, decide_launch(f), Launch_Refusal.Untiered)
}

@(test)
acquisition_refuses_rollback_and_hooks :: proc(t: ^testing.T) {
	f := Acquire_Facts{signature_ok = true, serial = 7, stored_serial = 7}
	testing.expect_value(t, decide_acquire(f), Acquire_Refusal.None)
	f.serial = 6
	testing.expect_value(t, decide_acquire(f), Acquire_Refusal.Serial_Rollback)
	f.serial, f.build_hooks = 8, true
	testing.expect_value(t, decide_acquire(f), Acquire_Refusal.Build_Hooks)
	f.installed = true
	testing.expect_value(t, decide_acquire(f), Acquire_Refusal.Installed)
}

@(private = "file")
MANIFEST :: `id = "demo"
name = "Demo"
version = "1.0.0"

[[actions]]
name = "report"
executable = "bin/run"
workflow_ids = ["demo/report"]

[[commands]]
name = "hello"
executable = "bin/run"
args = ["greet"]
cwd_access = "write"
flags = [{ name = "color", takes_value = true }]
`

@(test)
manifest_is_strict :: proc(t: ^testing.T) {
	m, ok := parse_manifest(MANIFEST)
	defer destroy_manifest(&m)
	testing.expect(t, ok)
	testing.expect_value(t, len(m.executables), 1)
	command, found := find_command(&m, "hello")
	testing.expect(t, found && command.cwd_write && command.has_flags)
	for bad in ([]string {
		"id = \"demo\"\nname = \"Demo\"\nversion = \"1.0.0\"\nextra = 1\n",
		"id = \"demo\"\nname = \"Demo\"\nversion = \"1.0.0\"\n[[commands]]\nname = \"x\"\nexecutable = \"../x\"\n",
		"id = \"demo\"\nname = \"Demo\"\nversion = \"1\"\n",
	}) {
		refused, accepted := parse_manifest(bad)
		destroy_manifest(&refused)
		testing.expect(t, !accepted, bad)
	}
}

@(test)
denials_cover_flagged_subcommands :: proc(t: ^testing.T) {
	m, ok := parse_manifest(MANIFEST)
	defer destroy_manifest(&m)
	testing.expect(t, ok)
	command, _ := find_command(&m, "hello")
	rules := []string{"hello greet loud"}
	testing.expect(t, command_allowed(command^, {"greet", "soft"}, rules))
	testing.expect(t, !command_allowed(command^, {"greet", "loud"}, rules))
	testing.expect(t, !command_allowed(command^, {"--color", "red", "greet", "loud"}, rules))
	testing.expect(t, !command_allowed(command^, {"--unknown", "greet"}, rules))
	testing.expect(t, !command_allowed(command^, {"greet"}, {"hello"}))
}

@(test)
arguments_stop_at_the_terminator :: proc(t: ^testing.T) {
	r := new(Plugin_Request)
	defer free(r)
	testing.expect(t, parse_plugin({"exec", "hello", "--", "--scope", "project"}, r))
	testing.expect_value(t, r.scope, Scope.Auto)
	testing.expect_value(t, len(r.trailing), 2)
	testing.expect(t, !parse_plugin({"exec", "--list", "hello"}, r))
	testing.expect(t, !parse_plugin({"exec", "--sandbox", "off", "hello"}, r))
	testing.expect(t, !parse_plugin({"download", "demo", "--dry-run", "--dry-run"}, r))
	_, ok := parse_node_install({"demo", "--scope=user", "--scope", "user"})
	testing.expect(t, !ok)
}

@(test)
tiers_and_protected_directories :: proc(t: ^testing.T) {
	tier, ok := required_tier({"mail:read", "mail:emit:send"}, false)
	testing.expect(t, ok && tier == reg.Tier.Emit)
	_, bad := required_tier({"mail"}, false)
	testing.expect(t, !bad)
	testing.expect(t, protected_cwd("/", "/h", "/h/.noko/plugins", "", "/opt/noko"))
	testing.expect(t, protected_cwd("/h", "/h", "/h/.noko/plugins", "", "/opt/noko"))
	testing.expect(t, protected_cwd("/p/.noko/plugins/x", "/h", "/h/.noko/plugins", "", "/opt/noko"))
	testing.expect(t, protected_cwd("/opt", "/h", "/h/.noko/plugins", "", "/opt/noko"))
	testing.expect(t, !protected_cwd("/p/work", "/h", "/h/.noko/plugins", "", "/opt/noko"))
}

// One signed release of `plugin` in `registry` and the key that signed it.
@(private = "file")
signed_index :: proc(t: ^testing.T, registry, plugin: string, keys: ^[1][32]u8) -> []u8 {
	seed: [32]u8
	for &b, i in seed {b = u8(i + 1)}
	private: ed25519.Private_Key
	testing.expect(t, ed25519.private_key_set_bytes(&private, seed[:]))
	public: ed25519.Public_Key
	ed25519.public_key_set_priv(&public, &private)
	ed25519.public_key_bytes(&public, keys[0][:])

	manifest := "id = \"demo\"\n"
	manifest_hex, key_hex: [64]u8
	digest := reg.digest_hex(transmute([]u8)manifest, &manifest_hex)
	key_id := reg.digest_hex(keys[0][:], &key_hex)
	archive := strings.repeat("a", 64, context.temp_allocator)
	pinned_manifest := strings.concatenate({"sha256:", digest}, context.temp_allocator)
	pinned_archive := strings.concatenate({"sha256:", archive}, context.temp_allocator)
	message := signing_message(registry, plugin, "1.0.0", "any", pinned_manifest, pinned_archive, 5, context.temp_allocator)
	signature: [64]u8
	ed25519.sign(&private, transmute([]u8)message, signature[:])
	b := strings.builder_make(context.temp_allocator)
	for part in ([]string {
		`{"registry":{"id":"`, registry, `"},"packages":[{"name":"`, plugin,
		`","archiveURL":"http://127.0.0.1:1/a","archiveSHA256":"`, pinned_archive,
		`","pluginRelease":{"registryId":"`, registry, `","pluginId":"`, plugin,
		`","version":"1.0.0","target":"any","manifestSHA256":"`, pinned_manifest,
		`","archiveSHA256":"`, pinned_archive,
		`","catalogSerial":5,"manifest":"id = \"demo\"\n","signatures":[{"keyId":"`, key_id,
		`","algorithm":"ed25519","signature":"`,
	}) {
		strings.write_string(&b, part)
	}
	digits := "0123456789abcdef"
	for byte in signature {
		strings.write_byte(&b, digits[byte >> 4])
		strings.write_byte(&b, digits[byte & 15])
	}
	strings.write_string(&b, `"}]}}]}`)
	return transmute([]u8)strings.to_string(b)
}

@(test)
release_needs_the_enrolled_signature :: proc(t: ^testing.T) {
	keys: [1][32]u8
	index := signed_index(t, "local", "demo", &keys)
	release, status := verify_release(index, "demo", "local", keys[:])
	testing.expect_value(t, status, Release_Error.None)
	testing.expect_value(t, release.catalog_serial, u64(5))
	destroy_release(&release)
	other := [1][32]u8{}
	refused, untrusted := verify_release(index, "demo", "local", other[:])
	destroy_release(&refused)
	testing.expect_value(t, untrusted, Release_Error.Untrusted)
}

@(test)
official_names_are_reserved :: proc(t: ^testing.T) {
	keys: [1][32]u8
	// Correctly signed by the enrolled key, so only the name rule can refuse it.
	mail := signed_index(t, "local", "gmail", &keys)
	reserved, mismatch := verify_release(mail, "gmail", "local", keys[:])
	destroy_release(&reserved)
	testing.expect_value(t, mismatch, Release_Error.Registry_Mismatch)

	// The enrolled key does not speak for the registry `default`.
	official := signed_index(t, "default", "gmail", &keys)
	refused, untrusted := verify_release(official, "gmail", "default", keys[:])
	destroy_release(&refused)
	testing.expect_value(t, untrusted, Release_Error.Untrusted)
}

@(private = "file")
INTENT_DIGEST :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

@(private = "file")
sample_intent :: proc(scope: Intent_Scope) -> Serial_Intent {
	return Serial_Intent {
		scope = scope, registry_id = "local", plugin_id = "demo", version = "1.0.0", target = "any",
		archive_sha256 = INTENT_DIGEST, serial = 18446744073709551615, root_path = "/store/installed/demo",
		manifest_sha256 = INTENT_DIGEST, tree_sha256 = INTENT_DIGEST,
	}
}

@(private = "file")
refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
a_serial_intent_round_trips_and_refuses_damage :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for scope in ([2]Intent_Scope{.User, .Project}) {
		want := sample_intent(scope)
		text, ok := encode_intent(want)
		if !testing.expect(t, ok) {return}
		got, read := decode_intent(text)
		testing.expect(t, read)
		testing.expect(t, got == want)

		for n in 0 ..< len(text) {
			_, cut := decode_intent(text[:n])
			testing.expectf(t, !cut, "cut at %d", n)
		}
		for n in 0 ..< len(text) {
			text[n] ~= 1
			_, changed := decode_intent(text)
			testing.expectf(t, !changed, "changed at %d", n)
			text[n] ~= 1
		}
		extended := make([]u8, len(text) + 1)
		copy(extended, text)
		extended[len(text)] = '\n'
		_, more := decode_intent(extended)
		testing.expect(t, !more)

		lost, made := encode_intent(want, mem.Allocator{refuse_allocation, nil})
		testing.expect(t, !made && lost == nil)
	}
	for bad in ([3]Serial_Intent{sample_intent(.Invalid), {}, sample_intent(.User)}) {
		intent := bad
		// The third row carries a line break, which would forge a field.
		if intent.scope == .User {intent.version = "1.0.0\nserial 1"}
		_, ok := encode_intent(intent)
		testing.expect(t, !ok)
	}
}

@(test)
recovery_advances_only_a_confirmed_matching_publication :: proc(t: ^testing.T) {
	intent := sample_intent(.User)
	intent.serial = 5
	confirmed := Recovery_Facts {
		scope = .User, state = .Confirmed, root_path = intent.root_path,
		manifest_sha256 = INTENT_DIGEST, tree_sha256 = INTENT_DIGEST, serial_known = true, recorded_serial = 4,
		// Spelled out, so that the comparison is against the published release
		// and not against the intent's own words.
		release = {registry = "local", plugin = "demo", version = "1.0.0", target = "any", artifact_sha256 = INTENT_DIGEST},
		release_known = true,
	}
	Row :: struct {
		facts:    Recovery_Facts,
		decision: Recovery,
		serial:   u64,
	}
	rows: [10]Row
	for &row in rows {row = {confirmed, .Mismatch, 0}}
	rows[0] = {confirmed, .Advance, 5}
	rows[1].facts.scope = .Project
	rows[2].facts.root_path = "/store/installed/other"
	rows[3].facts.manifest_sha256 = ""
	rows[4].facts.tree_sha256 = ""
	rows[5].facts.state, rows[5].decision = .Unknown, .Blocked
	rows[6].facts.state, rows[6].decision = .Unconfirmed, .Blocked
	rows[7].facts.state, rows[7].decision = .Absent, .Abandoned
	rows[8].facts.serial_known, rows[8].decision = false, .Blocked
	// What the first recovery recorded, or a later release.
	rows[9].facts.recorded_serial, rows[9].decision = 5, .Settled
	for row, i in rows {
		decision, serial := decide_recovery(intent, row.facts)
		testing.expectf(t, decision == row.decision && serial == row.serial, "row %d: %v %d", i, decision, serial)
	}
	later := confirmed
	later.recorded_serial = 9
	decision, serial := decide_recovery(intent, later)
	testing.expect(t, decision == .Settled && serial == 0)
	invalid, _ := decide_recovery({}, confirmed)
	testing.expect_value(t, invalid, Recovery.Blocked)

	// The installed files stay as intended while one part of the release differs,
	// in both scopes and whether or not the watermark already covers the serial.
	for scope in ([2]Intent_Scope{.User, .Project}) {
		intended := intent
		intended.scope = scope
		published := confirmed
		published.scope = scope
		for recorded in ([3]u64{4, 5, 9}) {
			published.recorded_serial = recorded
			match, proposed := decide_recovery(intended, published)
			if recorded < 5 {
				testing.expect(t, match == .Advance && proposed == 5)
			} else {
				testing.expect(t, match == .Settled && proposed == 0)
			}
			others: [5]Recovery_Facts
			for &other in others {other = published}
			others[0].release.registry = "other"
			others[1].release.plugin = "other"
			others[2].release.version = "1.0.1"
			others[3].release.target = "darwin-arm64"
			others[4].release.artifact_sha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
			for other, part in others {
				got, at := decide_recovery(intended, other)
				testing.expectf(t, got == .Mismatch && at == 0, "%v recorded %d part %d: %v %d", scope, recorded, part, got, at)
			}
			gaps: [7]Recovery_Facts
			for &gap in gaps {gap = published}
			gaps[0].release_known = false
			gaps[1].release = {}
			gaps[2].release.registry = ""
			gaps[3].release.plugin = ""
			gaps[4].release.version = ""
			gaps[5].release.target = ""
			gaps[6].release.artifact_sha256 = ""
			for gap, part in gaps {
				got, at := decide_recovery(intended, gap)
				testing.expectf(t, got == .Blocked && at == 0, "%v recorded %d gap %d: %v %d", scope, recorded, part, got, at)
			}
		}
	}
}

// Refuses the allocation numbered at, counted from one.
@(private = "file")
Refusing :: struct {
	backing:  runtime.Allocator,
	at, seen: int,
	hit:      bool,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.seen += 1
		if r.seen == r.at {
			r.hit = true
			return nil, .Out_Of_Memory
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A document that lost any allocation is refused: a shorter string or list
// would still read as a policy with fewer denials.
@(test)
a_lost_allocation_refuses_the_whole_document :: proc(t: ^testing.T) {
	TEXT :: "[plugin.exec]\ndenied_commands = [\"hello loud\", 'other']\nauto_install = false\n" +
		"[plugin.catalog]\nurl = \"http://127.0.0.1:9/i\"\nrow = {x = 1, y = \"two\"}\n[[plugin.rows]]\nname = \"r\"\n"
	defer free_all(context.temp_allocator)
	for at := 1; ; at += 1 {
		if at > 1000 {testing.fail_now(t, "the parse does not end")}
		r := Refusing{backing = context.temp_allocator, at = at}
		root, ok := parse_toml(TEXT, {refusing_proc, &r})
		if r.hit {
			testing.expectf(t, !ok, "allocation %d", at)
			continue
		}
		plugin, _ := lookup_table(root, "plugin")
		exec, _ := lookup_table(plugin, "exec")
		value, _ := lookup(exec, "denied_commands")
		list, is_list := value.(^List)
		if !testing.expect(t, ok && is_list && len(list.items) == 2) {return}
		testing.expect_value(t, list.items[0].(string), "hello loud")
		testing.expect_value(t, list.items[1].(string), "other")
		// The copy of the text, five tables, two lists and five quoted strings
		// at the least.
		testing.expect(t, at > 13)
		return
	}
}

@(test)
arguments_are_parsed_without_allocating :: proc(t: ^testing.T) {
	argv: [MAX_ARGS + 1]string
	for &word in argv {word = "--offline"}
	argv[0], argv[1] = "action", "demo"
	argv[2] = "report"
	context.allocator = mem.panic_allocator()
	request: Plugin_Request
	testing.expect(t, parse_plugin(argv[:MAX_ARGS], &request))
	testing.expect(t, request.offline && request.name == "report")
	testing.expect(t, !parse_plugin(argv[:], &request))
}
