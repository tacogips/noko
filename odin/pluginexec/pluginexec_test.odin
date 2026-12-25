#+test
package pluginexec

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
