#+test
package imagenative

import dd "../../desktopdelivery"
import "core:testing"

FIXTURE_SIGNING :: "mode = \"developer-id-plan\"\n" +
	"identity_ref = \"fixture-id\"\nteam_id = \"FAKE123456\"\nbundle_id = \"com.tacogips.noko.app\"\n" +
	"notary_profile = \"fixture-ref\"\ndomains = \"none\"\n"
FIXTURE_ROOT :: "/offline fixture"
FIXTURE_SOURCE :: FIXTURE_ROOT + "/source"
FIXTURE_APP :: FIXTURE_SOURCE + "/Noko.app"
FIXTURE_ZIP :: FIXTURE_ROOT + "/archive.zip"
FIXTURE_DMG :: FIXTURE_ROOT + "/noko-app-1.2.3-rc.1+offline-darwin-arm64.dmg"
FIXTURE_PLIST :: FIXTURE_ROOT + "/entitlements.plist"
FIXTURE_MOUNT :: FIXTURE_ROOT + "/m & n"
FIXTURE_KEYCHAIN :: FIXTURE_ROOT + "/synthetic keychain"
FIXTURE_DEVELOPER :: FIXTURE_ROOT + "/developer"
FIXTURE_SELECTOR :: "Developer ID Application: Offline Fixture"
FIXTURE_PROFILE :: "Offline Notary Profile"
FIXTURE_NOTARY :: FIXTURE_DEVELOPER + "/bin/notarytool"
FIXTURE_STAPLER :: FIXTURE_DEVELOPER + "/bin/stapler"
FIXTURE_APP_ID :: "a1234567-a123-4123-8123-0123456789ab"
FIXTURE_DMG_ID :: "b1234567-a123-4123-8123-0123456789ab"
FAKE_APP_JSON :: "{\n\"message\":\"fixture \\uD83D\\uDE00\",\"status\":\"Accepted\",\"id\":\"" + FIXTURE_APP_ID + "\"\n}\n"
FAKE_DMG_JSON :: "{\"id\":\"" + FIXTURE_DMG_ID + "\", \"status\":\"Accepted\"}"
FAKE_APP_UUID :: dd.ID{0xa1, 0x23, 0x45, 0x67, 0xa1, 0x23, 0x41, 0x23, 0x81, 0x23, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab}
FAKE_DMG_UUID :: dd.ID{0xb1, 0x23, 0x45, 0x67, 0xa1, 0x23, 0x41, 0x23, 0x81, 0x23, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab}
FAKE_PLIST_HEAD :: "<plist version=\"1.0\"><dict><key>system-entities</key><array>"
FAKE_PLIST_TAIL :: "</array></dict></plist>"
FAKE_DISK :: "<dict><key>dev-entry</key><string>/dev/disk77</string>" +
	"<key>content-hint</key><string>GUID_partition_scheme</string></dict>"
FAKE_EFI :: "<dict><key>dev-entry</key><string>/dev/disk77s1</string>" +
	"<key>unmapped-content-hint</key><string>C12A7328-F81F-11D2-BA4B-00A0C93EC93B</string>" +
	"<key>content-hint</key><string>EFI</string></dict>"
FAKE_HFS :: "<dict><key>dev-entry</key><string>/dev/disk77s2</string>" +
	"<key>volume-kind</key><string>hfs</string><key>mount-point</key><string>/offline fixture/m &amp; n</string>" +
	"<key>unmapped-content-hint</key><string>48465300-0000-11AA-AA11-00306543ECAC</string>" +
	"<key>content-hint</key><string>Apple_HFS</string></dict>"
FAKE_ATTACH_XML :: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
	"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
	FAKE_PLIST_HEAD + FAKE_EFI + FAKE_HFS + FAKE_DISK + FAKE_PLIST_TAIL + "\n"

FIXTURE_REQUIREMENT :: "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists" +
	" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"FAKE123456\""

Fixture :: struct {
	policy: Tool_Policy,
	authority: Tool_Authority,
	paths: Tool_Paths,
	keychain: Keychain_Observation,
	zip, dmg, entitlements: Named_Pin,
	mount: Mount_Observation,
}

fixture :: proc() -> Fixture {
	result := Fixture{
		authority = {
			attempt = {0 = 1}, scope = .Production, policy_digest = {0 = 2}, request_digest = {0 = 3},
			version = "1.2.3-rc.1+offline", signing_text = FIXTURE_SIGNING,
			network = {.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG}, deadline = 900,
		},
		paths = {
			source = FIXTURE_SOURCE, app = FIXTURE_APP, zip = FIXTURE_ZIP, dmg = FIXTURE_DMG,
			entitlements = FIXTURE_PLIST, mountpoint = FIXTURE_MOUNT,
		},
		zip = {FIXTURE_ZIP, {9, 1}, {0 = 4}},
		dmg = {FIXTURE_DMG, {9, 2}, {0 = 5}},
		entitlements = {FIXTURE_PLIST, {9, 3}, {
			0x55, 0xa9, 0xc3, 0xdb, 0xd2, 0xe3, 0x92, 0x57, 0x88, 0x61, 0x96, 0x84, 0xea, 0xce, 0x45, 0x6d,
			0xe8, 0xfc, 0xbd, 0xd4, 0xe0, 0xaf, 0xb6, 0x81, 0x23, 0x7c, 0xdc, 0xff, 0x36, 0xd6, 0xbd, 0xa9,
		}},
	}
	result.policy = {
		signing = {
			policy_digest = {0 = 2}, keychain_path = FIXTURE_KEYCHAIN, keychain_id = {9, 4},
			selector = FIXTURE_SELECTOR, profile = FIXTURE_PROFILE, team = "FAKE123456", leaf = {0 = 6},
		},
		identity_ref = "fixture-id", profile_ref = "fixture-ref", storage_id = "com.example.store",
		cli_id = "com.example.cli", developer_root = FIXTURE_DEVELOPER,
		tools = {
			.Invalid = {},
			.Codesign = {"/usr/bin/codesign", {9, 7}, {0 = 7}},
			.Ditto = {"/usr/bin/ditto", {9, 8}, {0 = 8}},
			.Notarytool = {FIXTURE_NOTARY, {9, 9}, {0 = 9}},
			.Stapler = {FIXTURE_STAPLER, {9, 10}, {0 = 10}},
			.Spctl = {"/usr/sbin/spctl", {9, 11}, {0 = 11}},
			.Hdiutil = {"/usr/bin/hdiutil", {9, 12}, {0 = 12}},
		},
		timeout = {.Invalid = 0, .Codesign = 30, .Ditto = 30, .Notarytool = 60, .Stapler = 30, .Spctl = 30, .Hdiutil = 30},
	}
	result.keychain = {result.policy.signing, true, true, true, true}
	result.mount = {
		image = result.dmg, mountpoint = FIXTURE_MOUNT, device = "/dev/disk77", volume_device = "/dev/disk77s2",
		mountpoint_id = {9, 20}, device_id = {10, 1}, volume_device_id = {10, 2},
		mounted_root = {11, 2}, mounted = true, read_only = true, unique_filesystem = true,
	}
	return result
}

fixture_preflight :: proc(f: ^Fixture, tool: Apple_Tool, nonce: u8, subject: Named_Pin = {}) -> Tool_Preflight {
	return {
		now = 100, invocation_id = {0 = nonce}, tool = f.policy.tools[tool], keychain = f.keychain,
		subject = subject, entitlements = f.entitlements, mountpoint_id = f.mount.mountpoint_id,
		authority_current = true, operands_held = true, output_absent = true, mountpoint_fresh = true,
		source_only_noko_app = true,
	}
}

fixture_exec :: proc(f: ^Fixture, invocation: ^Tool_Invocation, text: string = "") -> Tool_Execution {
	return {
		attempt = f.authority.attempt, invocation = invocation.id, request_digest = f.authority.request_digest,
		scope = f.authority.scope, intent = invocation.intent,
		started = 101, finished = 120, state = .Exited, exit_code = 0,
		tool_before = invocation.executable, tool_after = invocation.executable,
		keychain_before = f.keychain, keychain_after = f.keychain, authority_current = true,
		exact_launch = true, operands_held = true, cleanup_clean = true, reaped = true, mount_before = f.mount,
		stdout = transmute([]u8)text,
	}
}

expect_vector :: proc(t: ^testing.T, invocation: ^Tool_Invocation, expected: []string) {
	words, count := tool_argv(invocation)
	testing.expect_value(t, count, len(expected))
	for expected_word, i in expected {
		testing.expect_value(t, words[i], expected_word)
	}
}

@(test)
native_tool_vectors_and_fake_receipts :: proc(t: ^testing.T) {
	f := fixture()
	steps := [?]struct { intent: Tool_Intent, tool: Apple_Tool, words: []string }{
		{{.Sign, .Storage, false}, .Codesign, {
			"/usr/bin/codesign", "--force", "--sign", FIXTURE_SELECTOR, "--keychain", FIXTURE_KEYCHAIN, "--options",
			"runtime", "--timestamp", "--identifier", "com.example.store", FIXTURE_APP + "/Contents/MacOS/noko-storage",
		}},
		{{.Sign, .CLI, false}, .Codesign, {
			"/usr/bin/codesign", "--force", "--sign", FIXTURE_SELECTOR, "--keychain", FIXTURE_KEYCHAIN, "--options",
			"runtime", "--timestamp", "--identifier", "com.example.cli", FIXTURE_APP + "/Contents/MacOS/noko",
		}},
		{{.Sign, .Main, false}, .Codesign, {
			"/usr/bin/codesign", "--force", "--sign", FIXTURE_SELECTOR, "--keychain", FIXTURE_KEYCHAIN, "--options",
			"runtime", "--timestamp", "--identifier", "com.tacogips.noko.app", FIXTURE_APP + "/Contents/MacOS/noko-app",
		}},
		{{.Sign, .App, false}, .Codesign, {
			"/usr/bin/codesign", "--force", "--sign", FIXTURE_SELECTOR, "--keychain", FIXTURE_KEYCHAIN, "--options",
			"runtime", "--timestamp", "--identifier", "com.tacogips.noko.app", "--entitlements", FIXTURE_PLIST, FIXTURE_APP,
		}},
		{{.Verify_Signature, .Storage, false}, .Codesign, {
			"/usr/bin/codesign", "--verify", "--strict", "--verbose=2", "-R",
			"identifier \"com.example.store\" and " + FIXTURE_REQUIREMENT, FIXTURE_APP + "/Contents/MacOS/noko-storage",
		}},
		{{.Verify_Signature, .CLI, false}, .Codesign, {
			"/usr/bin/codesign", "--verify", "--strict", "--verbose=2", "-R",
			"identifier \"com.example.cli\" and " + FIXTURE_REQUIREMENT, FIXTURE_APP + "/Contents/MacOS/noko",
		}},
		{{.Verify_Signature, .Main, false}, .Codesign, {
			"/usr/bin/codesign", "--verify", "--strict", "--verbose=2", "-R",
			"identifier \"com.tacogips.noko.app\" and " + FIXTURE_REQUIREMENT, FIXTURE_APP + "/Contents/MacOS/noko-app",
		}},
		{{.Verify_Signature, .App, false}, .Codesign, {
			"/usr/bin/codesign", "--verify", "--strict", "--verbose=2", "-R",
			"identifier \"com.tacogips.noko.app\" and " + FIXTURE_REQUIREMENT, FIXTURE_APP,
		}},
		{{.Zip, .App, false}, .Ditto, {"/usr/bin/ditto", "-c", "-k", "--keepParent", FIXTURE_APP, FIXTURE_ZIP}},
		{{.Submit, .App, false}, .Notarytool, {
			FIXTURE_NOTARY, "submit", FIXTURE_ZIP, "--keychain-profile", FIXTURE_PROFILE,
			"--keychain", FIXTURE_KEYCHAIN, "--wait", "--output-format", "json",
		}},
		{{.Staple, .App, false}, .Stapler, {FIXTURE_STAPLER, "staple", FIXTURE_APP}},
		{{.Validate_Ticket, .App, false}, .Stapler, {FIXTURE_STAPLER, "validate", FIXTURE_APP}},
		{{.Assess, .App, false}, .Spctl, {"/usr/sbin/spctl", "--assess", "--type", "execute", FIXTURE_APP}},
		{{.Create_Image, .DMG, false}, .Hdiutil, {
			"/usr/bin/hdiutil", "create", "-volname", "Noko", "-srcfolder", FIXTURE_SOURCE, "-format", "UDZO", FIXTURE_DMG,
		}},
		{{.Sign, .DMG, false}, .Codesign, {
			"/usr/bin/codesign", "--sign", FIXTURE_SELECTOR, "--keychain", FIXTURE_KEYCHAIN, "--timestamp", FIXTURE_DMG,
		}},
		{{.Verify_Signature, .DMG, false}, .Codesign, {
			"/usr/bin/codesign", "--verify", "--strict", "--verbose=2", "-R", FIXTURE_REQUIREMENT, FIXTURE_DMG,
		}},
		{{.Submit, .DMG, false}, .Notarytool, {
			FIXTURE_NOTARY, "submit", FIXTURE_DMG, "--keychain-profile", FIXTURE_PROFILE,
			"--keychain", FIXTURE_KEYCHAIN, "--wait", "--output-format", "json",
		}},
		{{.Staple, .DMG, false}, .Stapler, {FIXTURE_STAPLER, "staple", FIXTURE_DMG}},
		{{.Validate_Ticket, .DMG, false}, .Stapler, {FIXTURE_STAPLER, "validate", FIXTURE_DMG}},
		{{.Assess, .DMG, false}, .Spctl, {
			"/usr/sbin/spctl", "--assess", "--type", "open", "--context", "context:primary-signature", FIXTURE_DMG,
		}},
		{{.Verify_Image, .DMG, false}, .Hdiutil, {"/usr/bin/hdiutil", "verify", FIXTURE_DMG}},
	}
	prior: Submission_Receipt
	for step, i in steps {
		is_app := step.intent.target == .App
		subject := f.zip if is_app else f.dmg
		pre := fixture_preflight(&f, step.tool, u8(i+1), subject)
		pre.prior_app = prior
		inv, err := build_tool(&f.policy, f.authority, f.paths, step.intent, pre)
		if !testing.expect_value(t, err, Tool_Error.None) do return
		expect_vector(t, &inv, step.words)
		execution := fixture_exec(&f, &inv)
		observation: Tool_Observation
		if step.intent.action == .Submit {
			execution.stdout = transmute([]u8)string(FAKE_APP_JSON if is_app else FAKE_DMG_JSON)
			observation.submission = {before = subject, after = subject}
		}
		receipt, result := interpret_tool_result(&inv, execution, observation)
		testing.expect_value(t, result, Tool_Error.None)
		testing.expect_value(t, receipt.intent, step.intent)
		testing.expect_value(t, receipt.invocation, pre.invocation_id)
		if step.intent.action == .Submit {
			expected := Submission_Receipt{
				attempt = f.authority.attempt, invocation = pre.invocation_id, request_digest = f.authority.request_digest,
				kind = .App_Zip if is_app else .DMG, input_digest = subject.digest,
				reply = {FAKE_APP_UUID if is_app else FAKE_DMG_UUID, .Accepted},
			}
			testing.expect_value(t, receipt.submission, expected)
			if is_app do prior = receipt.submission
		}
		execution.exit_code = 1
		denied, reason := interpret_tool_result(&inv, execution, observation)
		testing.expect_value(t, reason, Tool_Error.Failed)
		testing.expect_value(t, denied, Tool_Receipt{})
		execution.exit_code = 0
		execution.state = .Timed_Out
		_, reason = interpret_tool_result(&inv, execution, observation)
		testing.expect_value(t, reason, Tool_Error.Timeout)
		execution.state = .Cancelled
		_, reason = interpret_tool_result(&inv, execution, observation)
		testing.expect_value(t, reason, Tool_Error.Cancelled)
	}
}
