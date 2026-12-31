#+test
package localweb

import "core:testing"

@(private = "file")
BROWSER_GATE :: Gate{port = 8787, peer_loopback = true}

@(private = "file")
navigation_headers :: proc() -> [4]Header {
	return {
		{"Host", "127.0.0.1:8787"},
		{"Sec-Fetch-Mode", "navigate"},
		{"Sec-Fetch-Dest", "document"},
		{"Sec-Fetch-Site", "none"},
	}
}

@(private = "file")
expect_document :: proc(
	t: ^testing.T, label, method, target: string, headers: []Header,
	wanted: bool, refusal: Reject = .None, mounted: bool = true,
	announced: u64 = 0, gate: Gate = BROWSER_GATE,
) {
	scratch: [256]u8
	admitted, reject := admit(gate, method, target, headers, announced, scratch[:])
	testing.expectf(t, reject == refusal, "%s: admission %v, expected %v", label, reject, refusal)
	if reject == .None {
		selected := select_document(gate, admitted, method, target, headers, mounted)
		testing.expectf(t, selected == wanted, "%s: document selection %v, expected %v", label, selected, wanted)
	}
}

@(test)
browser_document_requires_exact_navigation_metadata :: proc(t: ^testing.T) {
	headers := navigation_headers()
	expect_document(t, "address bar", "GET", "/", headers[:], true)
	expect_document(t, "bare root", "GET", "/", headers[:1], false)
	expect_document(t, "unmounted", "GET", "/", headers[:], false, mounted = false)

	reload := [5]Header {
		{"hOsT", "127.0.0.1:8787"},
		{"sec-fetch-mode", "navigate"},
		{"SEC-FETCH-DEST", "document"},
		{"sEc-FeTcH-sItE", "same-origin"},
		{"oRiGiN", "http://127.0.0.1:8787"},
	}
	expect_document(t, "reload", "GET", "/", reload[:], true)

	for i in 1 ..< len(headers) {
		missing := headers
		missing[i] = {"Accept", "text/html"}
		expect_document(t, headers[i].name, "GET", "/", missing[:], false)
	}

	duplicates := [?]Header {
		{"sec-fetch-mode", "navigate"},
		{"sec-fetch-dest", "document"},
		{"sec-fetch-site", "none"},
	}
	for duplicate in duplicates {
		repeated: [5]Header
		copy(repeated[:], headers[:])
		repeated[4] = duplicate
		expect_document(t, duplicate.name, "GET", "/", repeated[:], false)
	}

	Case :: struct { index: int, value: string }
	for c in ([?]Case{
		{1, "cors"}, {1, "Navigate"}, {1, "navigate, navigate"}, {1, ""},
		{2, "iframe"}, {2, "Document"}, {2, "document\t"}, {2, ""},
		{3, "cross-site"}, {3, "same-site"}, {3, "None"}, {3, "none, same-origin"}, {3, ""},
	}) {
		changed := headers
		changed[c.index].value = c.value
		expect_document(t, c.value, "GET", "/", changed[:], false)
	}
}

@(test)
browser_document_requires_numeric_host_and_optional_exact_origin :: proc(t: ^testing.T) {
	headers := navigation_headers()
	expect_document(t, "missing Host", "GET", "/", headers[1:], false, .Invalid_Host)
	expect_document(t, "non-loopback peer", "GET", "/", headers[:], false, .Invalid_Host, gate = Gate{port = 8787})

	alias := headers
	alias[0].value = "localhost:8787"
	expect_document(t, "localhost Host", "GET", "/", alias[:], false)
	for value in ([?]string{"127.0.0.1", "127.0.0.1:8788", "127.0.0.1:08787", "127.0.0.1:8787, 127.0.0.1:8787", "[::1]:8787"}) {
		wrong := headers
		wrong[0].value = value
		expect_document(t, value, "GET", "/", wrong[:], false, .Invalid_Host)
	}

	extra: [6]Header
	copy(extra[:], headers[:])
	extra[4] = {"hOsT", "127.0.0.1:8787"}
	expect_document(t, "duplicate Host", "GET", "/", extra[:5], false, .Invalid_Host)
	for value in ([?]string{
		"", "null", "https://127.0.0.1:8787", "http://localhost:8787", "http://127.0.0.1:8788",
		"http://127.0.0.1:08787", "http://127.0.0.1:8787/", "http://127.0.0.1:8787 http://127.0.0.1:8787",
	}) {
		extra[4] = {"Origin", value}
		expect_document(t, value, "GET", "/", extra[:5], false)
	}
	extra[4] = {"Origin", "http://127.0.0.1:8787"}
	extra[5] = {"origin", "http://127.0.0.1:8787"}
	expect_document(t, "duplicate Origin", "GET", "/", extra[:], false, .Invalid_Origin)
	extra[4] = {"X-Noko-CSRF", "a"}
	extra[5] = {"X-Riela-CSRF", "a"}
	expect_document(t, "mixed CSRF aliases", "GET", "/", extra[:], false, .Invalid_Csrf)
	extra[4] = {"X-Noko-Profile", "a"}
	extra[5] = {"X-Riela-Profile", "a"}
	expect_document(t, "mixed profile aliases", "GET", "/", extra[:], false, .Invalid_Profile)
	extra[4] = {"Authorization", "Basic a"}
	expect_document(t, "malformed bearer", "GET", "/", extra[:5], false, .Invalid_Bearer)
}

@(test)
browser_document_preserves_route_method_and_body_admission :: proc(t: ^testing.T) {
	headers := navigation_headers()
	for target in ([?]string{"/?", "/?x", "/%3f", "/nope", "/favicon.ico", "/healthz", "/overview", "/api/v1/bootstrap", "/api/v1/auth/status"}) {
		expect_document(t, target, "GET", target, headers[:], false)
	}
	expect_document(t, "escaped slash", "GET", "/%2f", headers[:], false, .Invalid_Path)
	expect_document(t, "path traversal", "GET", "/%2e%2e", headers[:], false, .Invalid_Path)
	expect_document(t, "reserved path", "GET", "/api/v2/x", headers[:], false, .Not_Found)
	expect_document(t, "GraphQL POST refinement", "POST", "/graphql", headers[:], false, announced = 1)
	expect_document(t, "HEAD root", "HEAD", "/", headers[:], false)
	expect_document(t, "POST with announced body", "POST", "/", headers[:], false, .Method_Not_Allowed, announced = 1)
	expect_document(t, "lowercase method", "get", "/", headers[:], false, .Method_Not_Allowed)
	expect_document(t, "GET with announced body", "GET", "/", headers[:], false, .Body_Too_Large, announced = 1)

	scratch: [256]u8
	admitted, reject := admit(BROWSER_GATE, "GET", "/", headers[:], 0, scratch[:])
	if !testing.expect(t, reject == .None) {return}
	testing.expect(t, select_document(BROWSER_GATE, admitted, "GET", "/", headers[:], true))
	testing.expect_value(t, admitted.cap, u64(0))
	testing.expect(t, append_fits(0, 0, admitted.cap))
	testing.expect(t, !append_fits(0, 1, admitted.cap))

	fallback := reply_for(admitted.action, .Proven_Empty)
	testing.expect_value(t, fallback.status, 404)
	testing.expect_value(t, fallback.body, `{"error":"not_found"}`)
}
