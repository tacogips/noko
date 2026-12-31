#+test
#+build darwin
package connector_auth

import "core:mem"
import "core:strings"
import "core:testing"
import secret "../secret"

@(private)
WRIKE_POLICY :: `{"version":1,"family":"wrike","account":"work","subject":"tenant-a","role":"reader","credentialKind":"oauth","clientId":"client-a","owner":{"uid":501,"device":1,"inode":2},"origin":"https://www.wrike.com","operations":["tasks.get"],"targets":{"folder":"équipe"},"limits":{"tasks.get":1}}`

@(private = "file")
expect_record_status :: proc(t: ^testing.T, text, service, account: string, want: Status, loc := #caller_location) {
	record, st := decode(transmute([]u8)text, service, account)
	defer record_destroy(&record)
	testing.expect_value(t, st, want, loc = loc)
}

@(private)
bound_codec_roundtrip :: proc(t: ^testing.T) {
	grant := Grant{subject = "tenant-a", scopes = "wsReadOnly", client_id = "client-a", policy = WRIKE_POLICY}
	ok: bool
	grant.access, ok = secret.make_secret("synthetic-access")
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&grant.access)
	grant.refresh_key, ok = secret.make_secret("synthetic-refresh")
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&grant.refresh_key)
	grant.client_private, ok = secret.make_secret("synthetic-client-private")
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&grant.client_private)

	login := Login{0 = 1, 15 = 0xab}
	buffer: [MAX_RECORD + 1]u8
	data, fits := encode(buffer[:], "wrike", "work", 9, .Active, login, &grant)
	if !testing.expect(t, fits) {return}
	text := string(data)
	expected := "noko-bound-credential 1\ngeneration 9\nstate active\nlogin 010000000000000000000000000000ab\n" +
	            "service wrike\naccount work\nsubject tenant-a\nscopes wsReadOnly\nclient-id client-a\n" +
	            "client-private synthetic-client-private\nexpires-at 0\naccess synthetic-access\n" +
	            "refresh synthetic-refresh\npolicy " + WRIKE_POLICY + "\nend\n"
	testing.expect(t, text == expected, "bound record bytes")
	record, st := decode(data, "wrike", "work")
	defer record_destroy(&record)
	if !testing.expect_value(t, st, Status.Ok) {return}
	testing.expect_value(t, record.grant.policy, WRIKE_POLICY)
	testing.expect_value(t, record.login, login)
	testing.expect_value(t, record.grant.client_id, grant.client_id)
	testing.expect_value(t, secret.expose(record.grant.access), secret.expose(grant.access))
	testing.expect(t, raw_data(record.grant.policy) != raw_data(data[len(data) - len(WRIKE_POLICY) - len("\nend\n"):]), "decoded strings are owned")
	expect_record_status(t, text, "wrike", "other", .Corrupt)
	expect_record_status(t, text, "resend", "work", .Corrupt)
	for change in ([]struct{from, to: string, want: Status}{
		{"noko-bound-credential 1", "noko-bound-credential 2", .Too_New},
		{"noko-bound-credential 1", "noko-credential 2", .Corrupt},
		{"login 010000000000000000000000000000ab\n", "", .Corrupt},
		{"010000000000000000000000000000ab", "00000000000000000000000000000000", .Corrupt},
		{"subject tenant-a", "subject ", .Corrupt},
		{"policy " + WRIKE_POLICY + "\n", "", .Corrupt},
		{WRIKE_POLICY, "", .Corrupt},
		{WRIKE_POLICY, "\xff", .Corrupt},
		{WRIKE_POLICY, "embedded\rcontrol", .Corrupt},
		{"\nend\n", "\npolicy duplicate\nend\n", .Corrupt},
		{"\nend\n", "\nend\ntrailing", .Corrupt},
	}) {
		changed, replaced := strings.replace(text, change.from, change.to, 1, context.temp_allocator)
		if testing.expect(t, replaced) {expect_record_status(t, changed, "wrike", "work", change.want)}
	}

	// The record owns four text fields and three secrets. Refuse each copy
	// in turn and require complete cleanup under the tracking allocator.
	for fail_at in 0 ..< 8 {
		fault := Refused_At{backing = context.allocator, at = fail_at}
		allocator := mem.Allocator{refused_at, &fault}
		built, code := decode(data, "wrike", "work", allocator)
		if fail_at < 7 {
			testing.expect(t, code == .Memory && fault.hit && built == Record{}, "partial record published")
		} else {
			testing.expect(t, code == .Ok && !fault.hit, "last clean decode failed")
		}
		record_destroy(&built, allocator)
	}
}

@(private = "file")
bounded_text :: proc(size: int, letter: byte) -> string {
	text, err := make([]u8, size, context.temp_allocator)
	if err != nil {return ""}
	for &value in text {value = letter}
	return string(text)
}

@(private)
bound_codec_limits :: proc(t: ^testing.T, s: ^Store, root: string) {
	size := secret.MAX_BYTES
	max_text := bounded_text(size, 'a')
	over_text := bounded_text(size + 1, 'a')
	if !testing.expect(t, len(max_text) == size && len(over_text) == size + 1) {return}
	max_secret, ok := secret.make_secret(max_text)
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&max_secret)
	over_secret, made := secret.make_secret(over_text)
	defer secret.destroy(&over_secret)
	testing.expect(t, !made && over_secret == nil)

	// Fit an exact maximum policy independently of the total envelope.
	grant := Grant{subject = "tenant", access = max_secret, policy = max_text}
	_, st := put(s, "resend", "limits", grant, observed = Observed{})
	if !testing.expect_value(t, st, Status.Ok) {return}
	first, inspected := inspect(s, "resend", "limits", include_policy = true)
	defer summary_destroy(&first)
	if !testing.expect_value(t, inspected, Status.Ok) {return}
	testing.expect_value(t, len(first.policy), size)
	seen := Observed{first.state, first.generation, first.login}
	grant.policy = over_text
	_, st = put(s, "resend", "limits", grant, observed = seen)
	testing.expect_value(t, st, Status.Invalid)
	// Keep the envelope well below its limit while exceeding only the
	// policy field limit in the private decoder fixture.
	oversized, err := strings.concatenate({
		"noko-bound-credential 1\ngeneration 1\nstate active\nlogin 01000000000000000000000000000000\n",
		"service resend\naccount limits\nsubject tenant\nscopes \nclient-id \nclient-private \n",
		"expires-at 0\naccess synthetic\nrefresh \npolicy ", over_text, "\nend\n",
	}, context.temp_allocator)
	if !testing.expect(t, err == nil && len(oversized) < MAX_RECORD) {return}
	expect_record_status(t, oversized, "resend", "limits", .Corrupt)

	// Six separately valid fields fill the 96 KiB record including framing.
	grant.policy = max_text
	grant.scopes = max_text // five full fields, then size client_id to the remaining frame
	grant.refresh_key, grant.client_private = max_secret, max_secret // borrowed for encode/put
	buffer: [MAX_RECORD + 1]u8
	logical_login := Login{0 = 1}
	data, fits := encode(buffer[:], "resend", "limits", seen.generation + 1, .Active, logical_login, &grant)
	if !testing.expect(t, fits) {return}
	gap := MAX_RECORD - len(data)
	if !testing.expect(t, gap > 1 && gap < size) {return}
	grant.client_id = max_text[:gap]
	data, fits = encode(buffer[:], "resend", "limits", seen.generation + 1, .Active, logical_login, &grant)
	testing.expect(t, fits && len(data) == MAX_RECORD)
	expect_record_status(t, string(data), "resend", "limits", .Ok)
	_, st = put(s, "resend", "limits", grant, observed = seen)
	if !testing.expect_value(t, st, Status.Ok) {return}
	exact, exact_status := inspect(s, "resend", "limits", include_policy = true)
	defer summary_destroy(&exact)
	if !testing.expect_value(t, exact_status, Status.Ok) {return}
	paths_and_aggregate_limit(t, s, root, &grant, &exact, max_text[:gap + 1], buffer[:])
}
