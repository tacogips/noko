#+test
package runhost

import "core:testing"
import rs "../runstate"
import sg "../stepgrant"

@(test)
native_selectors_and_resume_are_exact :: proc(t: ^testing.T) {
	tail := []string{"--store", "/private/store", "--run-id", "3", "--authorize-launch",
		"--public-page", "Z.example,A.example.", "--public-search", "hn-algolia,bing-rss"}
	req, code := parse("resume", tail)
	testing.expect_value(t, code, Parse_Kind.Ok)
	grant, ok := native_selectors(req.native)
	testing.expect(t, ok && grant.providers == {.HN_Algolia, .Bing_RSS})
	testing.expect(t, native_host_allowed(&grant, "A.EXAMPLE.") && !native_host_allowed(&grant, "child.a.example"))
	testing.expect_value(t, string(grant.hosts[0][:grant.lengths[0]]), "a.example")
	for bad in ([5]string{"*.example", "a.example,A.example.", "127.0.0.1", "foo.local", "a.example,"}) {
		_, accepted := native_selectors({page = bad, authorized = true})
		testing.expect(t, !accepted)
	}
	testing.expect_value(t, native_resume_verdict(false, false, false), sg.Verdict.Refused)
	testing.expect_value(t, native_resume_verdict(false, false, true), sg.Verdict.Stop_Only)
	testing.expect_value(t, native_resume_verdict(true, false, true), sg.Verdict.Refused)
	testing.expect_value(t, native_resume_verdict(true, true, false), sg.Verdict.Granted)
}

@(test)
native_binding_uses_only_the_catalog_reader :: proc(t: ^testing.T) {
	coord := Catalog_Coord{id = "native", sequence = 2}
	boot: [16]u8
	rev, pin, fp: [32]u8
	coord.authority[0], boot[0], rev[0], pin[0], fp[0] = 1, 2, 1, 3, 4
	base := policy_digest(fp, boot, 8, 5, 1000, 0, ACCESS_CREATE_RULE)
	policy, ok := catalog_policy_digest(.Ordinary, coord, rev, pin, base, true)
	testing.expect(t, ok)
	header := rs.Header{identity = {7, rev, policy}, limit = 8, start_ms = 5, deadline_ms = 1000, commands = true}
	bytes, made := build_binding_catalog(.Ordinary, header, boot, fp, true)
	testing.expect(t, made && string(bytes[:8]) == BINDING_MAGIC_CATALOG_NATIVE)
	reopened, _, _, decoded := decode_binding_catalog(bytes[:])
	testing.expect(t, decoded && reopened == header)
	_, _, _, generic := decode_binding(bytes[:])
	testing.expect(t, !generic)
	snap: [CATALOG_SNAPSHOT_MAX]u8
	n, encoded := catalog_snapshot_encode(coord, &snap)
	testing.expect(t, encoded && catalog_binding_policy_ok(bytes[:], snap[:n], rev, pin))
	copy(bytes[:8], BINDING_MAGIC_CATALOG)
	digest := sha256(bytes[:200])
	copy(bytes[200:], digest[:])
	testing.expect(t, !catalog_binding_policy_ok(bytes[:], snap[:n], rev, pin))
}

@(test)
native_grant_families_are_exclusive :: proc(t: ^testing.T) {
	home :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	google :: "google-service.projects.list@demo"
	for sel in ([]Native_Selectors{
		{home = home, authorized = true},
		{connector = google, authorized = true},
		{page = "example.org", search = "bing-rss", authorized = true},
	}) {
		_, ok := native_selectors(sel)
		testing.expect(t, ok)
	}
	for sel in ([]Native_Selectors{
		{home = home, connector = google, authorized = true},
		{home = home, apply = home[:32], authorized = true},
		{home = home, confirm = home, authorized = true},
		{page = "example.org", connector = google, authorized = true},
		{search = "bing-rss", connector = google, authorized = true},
		{home = home, search = "bing-rss", authorized = true},
		{home = home, page = "example.org", authorized = true},
		{connector = google, apply = home[:32], confirm = home, authorized = true},
	}) {
		grant, ok := native_selectors(sel)
		testing.expect(t, !ok && grant == {})
	}
	tail := []string{"--store", "/private/store", "--run-id", "3", "--authorize-launch",
		"--connector-grant", google, "--home-assistant-grant", home}
	_, code := parse("resume", tail)
	testing.expect_value(t, code, Parse_Kind.Usage)
}
