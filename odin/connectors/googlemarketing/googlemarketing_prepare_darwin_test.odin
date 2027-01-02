#+test
package googlemarketing

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import google "../google"
import intent "../intentstore"
import secret "../secret"
import soc "../socialauth"
import spec "spec"

@(private = "file")
Prepare_Fixture :: struct {
	path: [1024]u8,
	dir: posix.FD,
}

@(private = "file")
prepare_fixture :: proc(t: ^testing.T, fixture: ^Prepare_Fixture) {
	base := posix.getenv("TMPDIR")
	if base == nil || len(string(base)) == 0 {testing.fail_now(t, "private TMPDIR required")}
	suffix :: "/marketing-prepare.XXXXXX"
	if len(string(base)) >= len(fixture.path)-len(suffix) {testing.fail_now(t, "fixture name too long")}
	n := copy(fixture.path[:], string(base))
	copy(fixture.path[n:], suffix)
	if posix.mkdtemp(&fixture.path[0]) == nil {testing.fail_now(t, "cannot create private fixture")}
	fixture.dir = posix.open(cstring(&fixture.path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fixture.dir < 0 {
		_ = posix.rmdir(cstring(&fixture.path[0]))
		testing.fail_now(t, "cannot open private fixture")
	}
}

@(private = "file")
prepare_drop_fixture :: proc(t: ^testing.T, fixture: ^Prepare_Fixture) {
	for leaf in ([]cstring{"approval.json", "credential", "login.packet", "alternate"}) {
		if posix.unlinkat(fixture.dir, leaf, {}) != .OK {
			testing.expect(t, posix.errno() == .ENOENT, "could not remove fixture leaf")
		}
	}
	testing.expect(t, posix.close(fixture.dir) == .OK, "fixture close")
	testing.expect(t, posix.rmdir(cstring(&fixture.path[0])) == .OK, "fixture was not empty")
}

@(private = "file")
prepare_fixture_write :: proc(dir: posix.FD, leaf: cstring, content: string) -> bool {
	fd := posix.openat(dir, leaf, {.WRONLY, .CREAT, .TRUNC, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	wrote := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && intent.write_all(fd, transmute([]u8)content)
	closed := posix.close(fd)
	return wrote && closed == .OK
}

@(private = "file")
prepare_fixture_call :: proc(fixture: ^Prepare_Fixture, check: bool, a := context.allocator) -> Prepare_Result {
	check_args := [5]string{"--check", "--read-grant", "approval.json", "--read-grant", "credential"}
	create_args := [6]string{"--read-grant", "approval.json", "--read-grant", "credential", "--create-grant", "login.packet"}
	tail := check_args[:] if check else create_args[:]
	return prepare_login_at(tail, cstring(&fixture.path[0]), a)
}

@(private = "file")
prepare_no_output :: proc(t: ^testing.T, fixture: ^Prepare_Fixture) {
	info: posix.stat_t
	result := posix.fstatat(fixture.dir, "login.packet", &info, {.SYMLINK_NOFOLLOW})
	testing.expect(t, result != .OK && posix.errno() == .ENOENT, "unexpected packet entry")
}

@(private = "file")
PREPARE_TEST_BYTES :: 96 * 1024

@(private = "file")
PREPARE_ADS_SCOPE :: "https://www.googleapis.com/auth/adwords"

@(private = "file")
PREPARE_INSTALLED :: `{"installed":{"client_id":"synthetic-client","auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://localhost"]}}`

@(private = "file")
PREPARE_WEB :: `{"web":{"client_id":"synthetic-client","client_secret":"synthetic-private","auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:43210/callback"]}}`

@(private = "file")
PREPARE_BEARER :: "9223372036854775807\nsynthetic-access\nsynthetic-refresh\nsynthetic-private\n"

@(private = "file")
PREPARE_DEVELOPER :: "0\nsynthetic-developer\n\n\n"

@(private = "file")
// fmt treats braces as format syntax. Escape both JSON objects in the template.
PREPARE_APPROVAL :: `{{"version":1,"approved":true,"owner":"local","account":"mr","role":"%s","mode":"%s","issuer":"https://accounts.google.com","subject":"synthetic-subject","client":"synthetic-client","scopes":"%s","rights":[%s],"targets":[%s],"roots":[""],"limits":{{"requestBytes":262144,"responseBytes":8388608,"fileBytes":0,"requests":%d,"seconds":120}}}}`

@(private = "file")
prepare_ads_approval :: proc(out: []u8, mode, scopes: string) -> string {
	return fmt.bprintf(out, PREPARE_APPROVAL, "google-ads:reader", mode, scopes, `"google-ads.agency-search"`, `"123"`, 1)
}

@(test)
prepare_login_exact_tails :: proc(t: ^testing.T) {
	for tail in ([][]string{
		{}, {"--help"}, {"-h", "--check"}, {"--check", "--read-grant", "credential", "--read-grant", "approval.json"},
		{"--check", "--read-grant", "approval.json", "--read-grant", "./credential"},
		{"--read-grant", "approval.json", "--read-grant", "credential", "--create-grant", "output"},
		{"--read-grant", "approval.json", "--read-grant", "credential", "--create-grant", "login.packet", "--check"},
		{"--check", "--read-grant", "approval.json", "--read-grant", "credential", "--token", "synthetic"},
		{"--check", "--read-grant", "approval.json", "--read-grant", "approval.json"},
	}) {
		testing.expect(t, prepare_login(tail, context.allocator) == .Usage, "malformed tail accepted")
	}
}

@(test)
prepare_login_exact_packets_and_no_replace :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	Case :: struct {mode, framing, credential, scopes: string, kind: soc.Credential_Kind}
	cases := [?]Case{
		{"pkce", "pkce", PREPARE_INSTALLED + "\n", PREPARE_ADS_SCOPE, .Bearer},
		{"pkce", "pkce", PREPARE_WEB, PREPARE_ADS_SCOPE, .Bearer},
		{"bearer-import", "import", PREPARE_BEARER, PREPARE_ADS_SCOPE, .Bearer},
		{"developer-import", "import", PREPARE_DEVELOPER, "", .App_Secret},
	}
	for row in cases {
		approval: [1024]u8
		testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", prepare_ads_approval(approval[:], row.mode, row.scopes)))
		testing.expect(t, prepare_fixture_write(fixture.dir, "credential", row.credential))
		testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok)
		prepare_no_output(t, &fixture)
		if !testing.expect(t, prepare_fixture_call(&fixture, false) == .Ok) {continue}

		rights := [1]soc.Right{{soc.Operation(spec.ID.Google_Ads_Agency_Search), "google-ads.agency-search"}}
		targets, roots := [1]string{"123"}, [1]string{""}
		p := soc.Policy{
			version = 1, profile = .Ads_Reader, origin = .Google_Ads, credential = row.kind,
			account = "mr", owner = "local", issuer = "https://accounts.google.com",
			subject = "synthetic-subject", client = "synthetic-client", scopes = row.scopes,
			rights = rights[:], targets = targets[:], roots = roots[:], limits = {262144, 8388608, 0, 1, 120},
		}
		encoded, status := soc.policy_encode(p, catalog)
		defer delete(encoded)
		if !testing.expect(t, status == .Ok) {continue}
		want: [4096]u8
		expected := fmt.bprintf(want[:], "noko.google-marketing.login.v1\n%s\n%d\n%s\n%s",
			row.framing, len(encoded), encoded, row.credential)
		actual: [4096]u8
		testing.expect(t, intent.read(fixture.dir, "login.packet", actual[:len(expected)]))
		testing.expect(t, string(actual[:len(expected)]) == expected, "exact v1 bytes")
		testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok, "check ignores the output entry")
		testing.expect(t, prepare_fixture_call(&fixture, false) == .Failed, "existing packet was accepted for replacement")
		testing.expect(t, intent.read(fixture.dir, "login.packet", actual[:len(expected)]))
		testing.expect(t, string(actual[:len(expected)]) == expected, "existing packet changed")
		testing.expect(t, posix.unlinkat(fixture.dir, "login.packet", {}) == .OK)
	}
}

@(test)
prepare_login_roles_and_bounds :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_BEARER))
	Case :: struct {profile: soc.Profile, id: spec.ID, targets: string, requests: int}
	for row in ([?]Case{
		{.Ads_Reader, .Google_Ads_Accessible_Customers, `""`, 1},
		{.Ads_Writer, .Google_Ads_Campaigns_Create, `""`, 1},
		{.Ads_Deleter, .Google_Ads_Remove_Campaigns, `"123","customers/123/campaigns/9"`, 1},
		{.Ads_Admin, .Google_Ads_Manager_Links_Link, `"123","456"`, 3},
		{.AdSense_Reader, .Adsense_Accounts, `""`, 1},
		{.AdMob_Reader, .Admob_Accounts, `""`, 1},
		{.AdMob_Writer, .Admob_Adunits_Create_Native_Plan, `"pub-123"`, 1},
		{.Analytics_Data_Reader, .Analytics_Data_Run_Report, `"properties/123"`, 1},
		{.Search_Console_Reader, .Search_Console_Search_Analytics, `"sc-domain:example.test"`, 1},
	}) {
		approval, right: [1024]u8
		name := fmt.bprintf(right[:], "%q", spec.get(row.id).name)
		text := fmt.bprintf(approval[:], PREPARE_APPROVAL, soc.role_text(row.profile), "bearer-import",
			soc.profile_info(row.profile).scopes, name, row.targets, row.requests)
		testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", text))
		testing.expectf(t, prepare_fixture_call(&fixture, true) == .Ok, "role %v", row.profile)
	}
	approval: [1024]u8
	text := fmt.bprintf(approval[:], PREPARE_APPROVAL, "google-ads:admin", "bearer-import",
		PREPARE_ADS_SCOPE, `"google-ads.manager-links.link"`, `"123","456"`, 2)
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", text))
	testing.expect(t, prepare_fixture_call(&fixture, true) == .Failed, "link needs three requests")

	text = fmt.bprintf(approval[:], PREPARE_APPROVAL, "google-ads:reader", "bearer-import",
		PREPARE_ADS_SCOPE, `"google-ads.agency-search"`, `"123"`, u64(max(u32)))
	maximum, replaced := strings.replace_all(text, "262144", "18446744073709551615")
	if !replaced {testing.fail_now(t, "could not build limit fixture")}
	defer delete(maximum)
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", maximum))
	testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok, "exact unsigned integer limits")
	prepare_no_output(t, &fixture)
}

@(test)
prepare_login_rejects_unapproved_decisions :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	approval: [1024]u8
	valid := prepare_ads_approval(approval[:], "bearer-import", PREPARE_ADS_SCOPE)
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_BEARER))
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", valid))
	if !testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok, "unmodified approval fixture") {return}
	for change in ([?][2]string{
		{`"version":1`, `"version":1.0`}, {`"version":1`, `"version":01`},
		{`"approved":true`, `"approved":false`}, {`"approved":true`, `"approved":"true"`},
		{`"approved":true`, `"approved":true,"approved":true`}, {`"owner":"local"`, `"owner":"other"`},
		{`"role":"google-ads:reader"`, `"role":"reader"`}, {"google-ads:reader", "admob:reader"},
		{"google-ads:reader", "google-service:reader"}, {"https://accounts.google.com", "https://example.test"},
		{`"subject":"synthetic-subject",`, ""}, {`"client":"synthetic-client"`, `"client":null`},
		{PREPARE_ADS_SCOPE, PREPARE_ADS_SCOPE + " https://www.googleapis.com/auth/other"},
		{`"google-ads.agency-search"`, `"google-ads.agency-search","google-ads.campaigns.create"`},
		{"google-ads.agency-search", "noko.connector.google-marketing.google-ads.agency-search"},
		{"google-ads.agency-search", "adsense.ad-units"}, {"google-ads.agency-search", "trends.api"},
		{`"123"`, `"*"`}, {`"123"`, `""`}, {`"123"`, `"123","124","123"`},
		{`"123"`, `"123",""`}, {`"123"`, `"","123"`}, {`"roots":[""]`, `"roots":["/"]`},
		{`"fileBytes":0`, `"fileBytes":-0`}, {`"fileBytes":0`, `"fileBytes":1`},
		{`"requestBytes":262144`, `"requestBytes":262143`}, {"8388608", "8388607"},
		{`"requests":1`, `"requests":4294967296`}, {`"seconds":120`, `"seconds":119`},
		{"262144", "18446744073709551616"}, {`"roots":[""]`, `"roots":[[""]]`}, {`"seconds":120`, `"seconds":120,"extra":0`},
		{`"seconds":120}}`, `"seconds":120}}{}`}, {"synthetic-subject", "\xff"},
	}) {
		mutated, replaced := strings.replace_all(valid, change[0], change[1])
		if !testing.expectf(t, replaced, "could not mutate approval field %q", change[0]) {return}
		defer delete(mutated)
		testing.expect(t, mutated != valid && prepare_fixture_write(fixture.dir, "approval.json", mutated))
		testing.expectf(t, prepare_fixture_call(&fixture, false) == .Failed, "decision accepted for mutation %q", change[0])
		prepare_no_output(t, &fixture)
	}
}

@(test)
prepare_login_rejects_bad_credentials :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	approval: [1024]u8
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", prepare_ads_approval(approval[:], "pkce", PREPARE_ADS_SCOPE)))
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_WEB))
	if !testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok, "unmodified web client fixture") {return}
	for change in ([?][2]string{
		{"synthetic-client", "different-client"},
		{`"client_id":"synthetic-client"`, `"client_id":"different","client_id":"synthetic-client"`},
		{"https://oauth2.googleapis.com/token", "https://example.test/token"},
		{"http://127.0.0.1:43210/callback", "http://127.0.0.1:43210/callback?unexpected"},
		{"http://127.0.0.1:43210/callback", "http://localhost"},
		{"synthetic-private", ""},
		{`}}`, `}}{}`},
	}) {
		mutated, replaced := strings.replace_all(PREPARE_WEB, change[0], change[1])
		if !replaced {testing.fail_now(t, "could not mutate fixture")}
		defer delete(mutated)
		testing.expect(t, mutated != PREPARE_WEB && prepare_fixture_write(fixture.dir, "credential", mutated))
		testing.expect(t, prepare_fixture_call(&fixture, true) == .Failed, "PKCE refusal")
	}
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", prepare_ads_approval(approval[:], "bearer-import", PREPARE_ADS_SCOPE)))
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_BEARER))
	if !testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok, "unmodified bearer fixture") {return}
	for text in ([?]string{
		PREPARE_DEVELOPER, "01\naccess\n\n\n", "-1\naccess\n\n\n", "9223372036854775808\naccess\n\n\n",
		"9223372036854775807\n\n\n\n", "9223372036854775807\nwith space\n\n\n",
		"9223372036854775807\naccess\r\n\n\n", "9223372036854775807\naccess\n\n",
		PREPARE_BEARER + "\n",
	}) {
		testing.expect(t, prepare_fixture_write(fixture.dir, "credential", text))
		testing.expect(t, prepare_fixture_call(&fixture, true) == .Failed, "bearer import refusal")
	}
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", prepare_ads_approval(approval[:], "developer-import", "")))
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_DEVELOPER))
	if !testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok, "unmodified developer fixture") {return}
	for text in ([?]string{PREPARE_BEARER, "0\nsynthetic-developer\nrefresh\n\n", "0\nsynthetic-developer\n\nprivate\n"}) {
		testing.expect(t, prepare_fixture_write(fixture.dir, "credential", text))
		testing.expect(t, prepare_fixture_call(&fixture, true) == .Failed, "developer import refusal")
	}
	prepare_no_output(t, &fixture)
}

@(test)
prepare_login_credential_kind_and_scopes :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	admob_readonly :: "https://www.googleapis.com/auth/admob.readonly"
	admob_report :: "https://www.googleapis.com/auth/admob.report"
	Case :: struct {
		role, mode, scopes, right, credential: string,
		want: Prepare_Result,
	}
	for row, i in ([?]Case{
		{"admob:reader", "bearer-import", admob_readonly + " " + admob_report, `"admob.accounts"`, PREPARE_BEARER, .Ok},
		{"admob:reader", "bearer-import", admob_readonly, `"admob.accounts"`, PREPARE_BEARER, .Failed},
		{"admob:reader", "bearer-import", admob_report + " " + admob_readonly, `"admob.accounts"`, PREPARE_BEARER, .Failed},
		{"admob:reader", "developer-import", "", `"admob.accounts"`, PREPARE_DEVELOPER, .Failed},
		{"google-ads:writer", "bearer-import", PREPARE_ADS_SCOPE, `"google-ads.campaigns.create"`, PREPARE_BEARER, .Ok},
		{"google-ads:writer", "developer-import", "", `"google-ads.campaigns.create"`, PREPARE_DEVELOPER, .Failed},
		{"google-ads:reader", "developer-import", "", `"google-ads.accessible-customers"`, PREPARE_DEVELOPER, .Ok},
		{"google-ads:reader", "developer-import", PREPARE_ADS_SCOPE, `"google-ads.accessible-customers"`, PREPARE_DEVELOPER, .Failed},
		{"google-ads:reader", "import", "", `"google-ads.accessible-customers"`, PREPARE_DEVELOPER, .Failed},
	}) {
		approval: [1024]u8
		text := fmt.bprintf(approval[:], PREPARE_APPROVAL, row.role, row.mode, row.scopes, row.right, `""`, 1)
		if !testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", text)) ||
		   !testing.expect(t, prepare_fixture_write(fixture.dir, "credential", row.credential)) {return}
		testing.expectf(t, prepare_fixture_call(&fixture, true) == row.want, "credential kind and scopes case %d", i)
		prepare_no_output(t, &fixture)
	}
}

@(test)
prepare_login_exact_size_limits :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	approval: [1024]u8
	bytes, alloc := make([]u8, PREPARE_TEST_BYTES + 1)
	if alloc != nil {testing.fail_now(t, "size fixture allocation")}
	defer delete(bytes)
	for &byte in bytes {byte = ' '}
	copy(bytes, prepare_ads_approval(approval[:], "pkce", PREPARE_ADS_SCOPE))
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", string(bytes[:PREPARE_TEST_BYTES])))
	copy(bytes, PREPARE_INSTALLED)
	// Keep the remaining credential bytes JSON whitespace, including any
	// positions that held the longer approval above.
	for &byte in bytes[len(PREPARE_INSTALLED):] {byte = ' '}
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", string(bytes[:google.MAX_CLIENT_FILE])))
	testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok, "exact file limits")
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", string(bytes[:google.MAX_CLIENT_FILE + 1])))
	testing.expect(t, prepare_fixture_call(&fixture, true) == .Failed, "client file exceeds its limit")
	for &byte in bytes {byte = ' '}
	copy(bytes, prepare_ads_approval(approval[:], "developer-import", ""))
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", string(bytes)))
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_DEVELOPER))
	testing.expect(t, prepare_fixture_call(&fixture, true) == .Failed, "approval exceeds its limit")
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", string(bytes[:PREPARE_TEST_BYTES])))
	copy(bytes, "0\n")
	for &byte in bytes[2:2+secret.MAX_BYTES+1] {byte = 'x'}
	for n in ([?]int{secret.MAX_BYTES, secret.MAX_BYTES + 1}) {
		copy(bytes[2+n:], "\n\n\n")
		testing.expect(t, prepare_fixture_write(fixture.dir, "credential", string(bytes[:n+5])))
		want: Prepare_Result = .Ok if n == secret.MAX_BYTES else .Failed
		testing.expect(t, prepare_fixture_call(&fixture, true) == want, "developer token byte limit")
		bytes[n+2] = 'x'
	}
	prepare_no_output(t, &fixture)
}

@(test)
prepare_login_custody_and_special_files :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	approval: [1024]u8
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", prepare_ads_approval(approval[:], "developer-import", "")))
	testing.expect(t, prepare_fixture_write(fixture.dir, "alternate", PREPARE_DEVELOPER))
	testing.expect(t, posix.symlinkat("alternate", fixture.dir, "credential") == .OK)
	testing.expect(t, prepare_fixture_call(&fixture, false) == .Failed)
	testing.expect(t, posix.unlinkat(fixture.dir, "credential", {}) == .OK)
	testing.expect(t, posix.linkat(fixture.dir, "alternate", fixture.dir, "credential", {}) == .OK)
	testing.expect(t, prepare_fixture_call(&fixture, false) == .Failed)
	testing.expect(t, posix.unlinkat(fixture.dir, "credential", {}) == .OK)
	testing.expect(t, posix.mkfifoat(fixture.dir, "credential", {.IRUSR, .IWUSR}) == .OK)
	testing.expect(t, prepare_fixture_call(&fixture, false) == .Failed)
	testing.expect(t, posix.unlinkat(fixture.dir, "credential", {}) == .OK)
	testing.expect(t, posix.renameat(fixture.dir, "alternate", fixture.dir, "credential") == .OK)
	testing.expect(t, posix.fchmodat(fixture.dir, "credential", {.IRUSR}, {}) == .OK)
	testing.expect(t, prepare_fixture_call(&fixture, false) == .Failed)
	testing.expect(t, posix.fchmodat(fixture.dir, "credential", {.IRUSR, .IWUSR}, {}) == .OK)
	testing.expect(t, posix.fchmod(fixture.dir, {.IRUSR, .IWUSR, .IXUSR, .IXGRP}) == .OK)
	testing.expect(t, prepare_fixture_call(&fixture, false) == .Failed)
	testing.expect(t, posix.fchmod(fixture.dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	prepare_no_output(t, &fixture)
	testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok, "private fixture still usable")
}


foreign import prepare_acl_libc "system:c"

@(default_calling_convention = "c")
foreign prepare_acl_libc {
	@(private = "file", link_name = "acl_init")
	prepare_acl_init :: proc(count: i32) -> rawptr ---
	@(private = "file", link_name = "acl_create_entry")
	prepare_acl_entry :: proc(acl, entry: ^rawptr) -> i32 ---
	@(private = "file", link_name = "acl_set_tag_type")
	prepare_acl_tag :: proc(entry: rawptr, tag: u32) -> i32 ---
	@(private = "file", link_name = "acl_set_permset_mask_np")
	prepare_acl_mask :: proc(entry: rawptr, rights: u64) -> i32 ---
	@(private = "file", link_name = "acl_set_qualifier")
	prepare_acl_subject :: proc(entry: rawptr, subject: ^[16]u8) -> i32 ---
	@(private = "file", link_name = "acl_set_fd_np")
	prepare_acl_set :: proc(fd: i32, acl: rawptr, kind: i32) -> i32 ---
	@(private = "file", link_name = "acl_free")
	prepare_acl_free :: proc(owned: rawptr) -> i32 ---
}

@(private = "file")
prepare_fixture_acl :: proc(fd: posix.FD, add_entry: bool) -> bool {
	acl := prepare_acl_init(1 if add_entry else 0)
	if acl == nil {return false}
	ok := true
	if add_entry {
		entry: rawptr
		// Darwin's well-known Everyone UUID. The entry only allows reading
		// the synthetic fixture and stays within its private directory.
		subject := [16]u8{0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0, 0, 0, 0x0c}
		ok = prepare_acl_entry(&acl, &entry) == 0 && entry != nil &&
			prepare_acl_tag(entry, 1) == 0 && prepare_acl_mask(entry, 0x02) == 0 &&
			prepare_acl_subject(entry, &subject) == 0
	}
	ok = ok && prepare_acl_set(i32(fd), acl, 0x100) == 0
	return prepare_acl_free(acl) == 0 && ok
}

@(test)
prepare_login_rejects_extended_acl :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	approval: [1024]u8
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", prepare_ads_approval(approval[:], "developer-import", "")))
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_DEVELOPER))
	fd := posix.openat(fixture.dir, "credential", {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {return}
	defer {testing.expect(t, posix.close(fd) == .OK)}
	testing.expect(t, prepare_fixture_acl(fd, true), "fixture input ACL")
	testing.expect(t, prepare_fixture_call(&fixture, false) == .Failed)
	testing.expect(t, prepare_fixture_acl(fd, false), "clear input ACL")
	testing.expect(t, prepare_fixture_acl(fixture.dir, true), "fixture directory ACL")
	testing.expect(t, prepare_fixture_call(&fixture, false) == .Failed)
	testing.expect(t, prepare_fixture_acl(fixture.dir, false), "clear directory ACL")
	prepare_no_output(t, &fixture)
	testing.expect(t, prepare_fixture_call(&fixture, true) == .Ok)
}

@(private = "file")
Prepare_Test_Allocator :: struct {
	backing: mem.Allocator,
	attempts, fail_at: int,
	dir: posix.FD,
	change: enum {None, Substitute, Mutate, Truncate, Compete},
	changed: bool,
}

@(private = "file")
prepare_test_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	a := (^Prepare_Test_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		attempt := a.attempts
		a.attempts += 1
		if attempt == a.fail_at {return nil, .Out_Of_Memory}
		switch a.change {
		case .None:
		case .Substitute:
			if size == PREPARE_TEST_BYTES {
				a.changed = posix.renameat(a.dir, "alternate", a.dir, "credential") == .OK
			}
		case .Mutate:
			if size == PREPARE_TEST_BYTES {
				a.changed = prepare_fixture_write(a.dir, "credential", "0\nsynthetic-replaced!\n\n\n")
			}
		case .Truncate:
			if size == len(PREPARE_DEVELOPER) {
				a.changed = prepare_fixture_write(a.dir, "credential", "0\nshort\n\n\n")
			}
		case .Compete:
			if size == PREPARE_TEST_BYTES {
				a.changed = prepare_fixture_write(a.dir, "login.packet", "competing private output")
			}
		}
	}
	return a.backing.procedure(a.backing.data, mode, size, alignment, old, old_size, location)
}

@(test)
prepare_login_allocation_failures_and_publication_races :: proc(t: ^testing.T) {
	fixture: Prepare_Fixture
	prepare_fixture(t, &fixture)
	defer prepare_drop_fixture(t, &fixture)
	approval: [1024]u8
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", prepare_ads_approval(approval[:], "pkce", PREPARE_ADS_SCOPE)))
	testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_WEB))
	a := Prepare_Test_Allocator{backing = context.allocator, fail_at = -1, dir = fixture.dir}
	if !testing.expect(t, prepare_fixture_call(&fixture, true, {prepare_test_allocator, &a}) == .Ok,
	                   "unmodified allocation fixture") {return}
	count := a.attempts
	for i in 0..<count {
		a.attempts, a.fail_at = 0, i
		testing.expectf(t, prepare_fixture_call(&fixture, false, {prepare_test_allocator, &a}) == .Failed,
			"allocation failure %d was ignored", i)
		prepare_no_output(t, &fixture)
	}
	a.fail_at = -1
	testing.expect(t, prepare_fixture_write(fixture.dir, "approval.json", prepare_ads_approval(approval[:], "developer-import", "")))
	for change in ([?]type_of(a.change){.Substitute, .Mutate, .Truncate, .Compete}) {
		testing.expect(t, prepare_fixture_write(fixture.dir, "credential", PREPARE_DEVELOPER))
		testing.expect(t, prepare_fixture_write(fixture.dir, "alternate", PREPARE_DEVELOPER))
		a.change, a.changed = change, false
		testing.expect(t, prepare_fixture_call(&fixture, false, {prepare_test_allocator, &a}) == .Failed)
		testing.expect(t, a.changed, "fault did not reach the production path")
		if change == .Compete {
			want :: "competing private output"
			actual: [len(want)]u8
			testing.expect(t, intent.read(fixture.dir, "login.packet", actual[:]))
			testing.expect(t, string(actual[:]) == want, "competing entry changed")
			testing.expect(t, posix.unlinkat(fixture.dir, "login.packet", {}) == .OK)
		}
		prepare_no_output(t, &fixture)
	}
}
