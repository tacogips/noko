#+test
package serviceapi

import sm "../servicemanifest"
import gql "../../vendor/odin-graphql/graphql"
import "core:mem"
import "core:strings"
import "core:testing"

// -- fixtures ---------------------------------------------------------------

// Digest with a recognizable byte ramp so expected hex is written out by hand below.
@(private = "file")
ramp :: proc(seed: u8) -> (d: sm.Digest) {
	for i in 0 ..< 32 {d[i] = seed + u8(i)}
	return
}

@(private = "file")
HEX_REV :: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
@(private = "file")
HEX_O1 :: "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f"
@(private = "file")
HEX_D1 :: "404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f"
@(private = "file")
HEX_O2 :: "606162636465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f"
@(private = "file")
HEX_D2 :: "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"
@(private = "file")
HEX_O3 :: "a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf"
@(private = "file")
HEX_D3 :: "c0c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3d4d5d6d7d8d9dadbdcdddedf"

// Runtime join of strings in the temporary allocator.
@(private = "file")
cat :: proc(parts: ..string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for p in parts {strings.write_string(&b, p)}
	return strings.to_string(b)
}

@(private = "file")
spaces :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< n {strings.write_byte(&b, ' ')}
	return strings.to_string(b)
}

@(private = "file")
LIST_CHOICES := [2]string{"fast", "safe"}
@(private = "file")
LIST_ARGS := [3]sm.Arg_Spec {
	{name = "verbose", kind = .Flag, repeatable = true},
	{name = "limit", kind = .Number, required = true, min = 1, max = 50},
	{name = "mode", kind = .Text, choices = LIST_CHOICES[:]},
}
@(private = "file")
DETECT_ARGS := [2]sm.Arg_Spec {
	{name = "directory", kind = .Text, required = true},
	{name = "file", kind = .Text, required = true, repeatable = true, min = 1, max = 4},
}

// Three rows in ID order: an external declaration, a read connector and a discover
// only connector. The catalog owns nothing but its row list.
@(private = "file")
hand_catalog :: proc() -> (c: sm.Catalog) {
	c.revision = ramp(0)
	append(
		&c.rows,
		sm.Row {
			id = "acme/command/list",
			version = 1,
			kind = "command",
			origin = .External,
			origin_digest = ramp(0x20),
			digest = ramp(0x40),
			required = {.Read},
			input = "list_request",
			output = "list_result",
			args = LIST_ARGS[:],
			availability = .External_Handler_Missing,
		},
	)
	append(
		&c.rows,
		sm.Row {
			id = "noko.document.detect",
			version = 1,
			kind = "connector",
			origin = .Builtin,
			origin_digest = ramp(0x60),
			digest = ramp(0x80),
			required = {.Read},
			input = "detect_request",
			output = "classification",
			args = DETECT_ARGS[:],
			availability = .Executable,
		},
	)
	append(
		&c.rows,
		sm.Row {
			id = "noko.status",
			version = 2,
			kind = "connector",
			origin = .Builtin,
			origin_digest = ramp(0xa0),
			digest = ramp(0xc0),
			required = {},
			input = "status_request",
			output = "status_result",
			availability = .Executable,
		},
	)
	return
}

@(private = "file")
envelope :: proc(query: string, extra := "") -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"query":"`)
	for ch in transmute([]u8)query {
		switch ch {
		case '"': strings.write_string(&b, `\"`)
		case '\\': strings.write_string(&b, `\\`)
		case '\n': strings.write_string(&b, `\n`)
		case: strings.write_byte(&b, ch)
		}
	}
	strings.write_string(&b, `"`)
	strings.write_string(&b, extra)
	strings.write_string(&b, `}`)
	return strings.to_string(b)
}

@(private = "file")
Call :: struct {
	resp: gql.Response,
	err:  gql.Exec_Error,
	text: string,
}

@(private = "file")
call :: proc(api: ^Api, body: string) -> (c: Call) {
	c.resp, c.err = execute(api, principal(api), transmute([]byte)body)
	c.text = string(c.resp.body)
	return
}

@(private = "file")
finish :: proc(c: ^Call) {
	gql.destroy_response(&c.resp, context.allocator)
	c^ = {}
}

@(private = "file")
no_data :: proc(text: string) -> bool {
	return !strings.contains(text, `"data":{`) && !strings.contains(text, `"rows"`)
}

// -- exact projections --------------------------------------------------------

@(private = "file")
LIST_JSON :: `{"id":"acme/command/list","version":1,"kind":"command","origin":"external","originDigest":"` + HEX_O1 + `","digest":"` + HEX_D1 + `","requiredScopes":["read"],"input":"list_request","output":"list_result","availability":"declared","reason":"external_handler_missing","arguments":[{"name":"verbose","type":"flag","required":false,"repeatable":true},{"name":"limit","type":"number","required":true,"repeatable":false,"min":1,"max":50},{"name":"mode","type":"text","required":false,"repeatable":false,"choices":["fast","safe"]}]}`
@(private = "file")
DETECT_JSON :: `{"id":"noko.document.detect","version":1,"kind":"connector","origin":"builtin","originDigest":"` + HEX_O2 + `","digest":"` + HEX_D2 + `","requiredScopes":["read"],"input":"detect_request","output":"classification","availability":"executable","reason":"","arguments":[{"name":"directory","type":"text","required":true,"repeatable":false},{"name":"file","type":"text","required":true,"repeatable":true,"min":1,"max":4}]}`
@(private = "file")
STATUS_JSON :: `{"id":"noko.status","version":2,"kind":"connector","origin":"builtin","originDigest":"` + HEX_O3 + `","digest":"` + HEX_D3 + `","requiredScopes":[],"input":"status_request","output":"status_result","availability":"executable","reason":"","arguments":[]}`

@(test)
plain_json_is_exact :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	render_discover_json(&b, &c, []int{0, 1, 2}, "reader", {.Discover, .Read})
	want := `{"revision":"` + HEX_REV + `","profile":"reader","scopes":["discover","read"],"rows":[` + LIST_JSON + `,` + DETECT_JSON + `,` + STATUS_JSON + "]}\n"
	testing.expect_value(t, strings.to_string(b), want)

	strings.builder_reset(&b)
	render_discover_json(&b, &c, []int{2}, "inspect", {.Discover})
	want = `{"revision":"` + HEX_REV + `","profile":"inspect","scopes":["discover"],"rows":[` + STATUS_JSON + "]}\n"
	testing.expect_value(t, strings.to_string(b), want)
}

@(test)
graphql_projection_is_exact :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	q := `{ serviceManifest(id: "acme/command/list") { profile scopes rows { id version origin requiredScopes availability reason arguments { name type required repeatable min max choices } } } }`
	body := envelope(q)
	defer delete(body)
	r := call(&api, body)
	defer finish(&r)
	testing.expect_value(t, r.err, gql.Exec_Error.None)
	testing.expect_value(t, r.resp.outcome, gql.Outcome.Data)
	want := `{"data":{"serviceManifest":{"profile":"reader","scopes":["discover","read"],"rows":[{"id":"acme/command/list","version":1,"origin":"external","requiredScopes":["read"],"availability":"declared","reason":"external_handler_missing","arguments":[{"name":"verbose","type":"flag","required":false,"repeatable":true,"min":null,"max":null,"choices":[]},{"name":"limit","type":"number","required":true,"repeatable":false,"min":1,"max":50,"choices":[]},{"name":"mode","type":"text","required":false,"repeatable":false,"min":null,"max":null,"choices":["fast","safe"]}]}]}}}`
	testing.expect_value(t, r.text, want)
}

@(test)
digests_and_contracts_match_the_plain_json :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	body := envelope(`{ serviceManifest { revision rows { id originDigest digest input output kind } } }`)
	defer delete(body)
	r := call(&api, body)
	defer finish(&r)
	testing.expect_value(t, r.resp.outcome, gql.Outcome.Data)
	want := `{"data":{"serviceManifest":{"revision":"` + HEX_REV + `","rows":[` +
		`{"id":"acme/command/list","originDigest":"` + HEX_O1 + `","digest":"` + HEX_D1 + `","input":"list_request","output":"list_result","kind":"command"},` +
		`{"id":"noko.document.detect","originDigest":"` + HEX_O2 + `","digest":"` + HEX_D2 + `","input":"detect_request","output":"classification","kind":"connector"},` +
		`{"id":"noko.status","originDigest":"` + HEX_O3 + `","digest":"` + HEX_D3 + `","input":"status_request","output":"status_result","kind":"connector"}]}}}`
	testing.expect_value(t, r.text, want)
}

// -- scopes and arguments ---------------------------------------------------------

@(private = "file")
expect_ids :: proc(t: ^testing.T, api: ^Api, query: string, want: string, variables := "") {
	body := envelope(query, variables)
	defer delete(body)
	r := call(api, body)
	defer finish(&r)
	testing.expect_value(t, r.resp.outcome, gql.Outcome.Data)
	testing.expect_value(t, r.text, want)
}

@(test)
profiles_filter_by_entire_required_set :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	inspect, reader: Api
	testing.expect(t, init(&inspect, &c, sm.PROFILE_INSPECT))
	testing.expect(t, init(&reader, &c, sm.PROFILE_READER))
	q := `{ serviceManifest { rows { id } } }`
	expect_ids(t, &inspect, q, `{"data":{"serviceManifest":{"rows":[{"id":"noko.status"}]}}}`)
	expect_ids(t, &reader, q, `{"data":{"serviceManifest":{"rows":[{"id":"acme/command/list"},{"id":"noko.document.detect"},{"id":"noko.status"}]}}}`)
	// A request narrows the ceiling.
	expect_ids(t, &reader, `{ serviceManifest(scopes: [discover]) { scopes rows { id } } }`, `{"data":{"serviceManifest":{"scopes":["discover"],"rows":[{"id":"noko.status"}]}}}`)
	expect_ids(t, &reader, `{ serviceManifest(scopes: [read, discover]) { scopes } }`, `{"data":{"serviceManifest":{"scopes":["discover","read"]}}}`)
	expect_ids(t, &reader, `{ serviceManifest(executableOnly: true) { rows { id } } }`, `{"data":{"serviceManifest":{"rows":[{"id":"noko.document.detect"},{"id":"noko.status"}]}}}`)
	expect_ids(t, &reader, `{ serviceManifest(id: "noko.status", executableOnly: true) { rows { id version } } }`, `{"data":{"serviceManifest":{"rows":[{"id":"noko.status","version":2}]}}}`)
}

@(test)
variables_map_to_the_same_request :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	q := `query Q($s: [ServiceScope!], $i: String, $e: Boolean) { serviceManifest(scopes: $s, id: $i, executableOnly: $e) { scopes rows { id } } }`
	expect_ids(t, &api, q, `{"data":{"serviceManifest":{"scopes":["discover"],"rows":[{"id":"noko.status"}]}}}`, `,"variables":{"s":["discover"]}`)
	expect_ids(t, &api, q, `{"data":{"serviceManifest":{"scopes":["discover","read"],"rows":[{"id":"noko.document.detect"}]}}}`, `,"variables":{"i":"noko.document.detect","e":true}`)
	expect_ids(t, &api, q, `{"data":{"serviceManifest":{"scopes":["discover","read"],"rows":[{"id":"acme/command/list"},{"id":"noko.document.detect"},{"id":"noko.status"}]}}}`, `,"variables":null`)

	// Wrong variable types and unknown scopes are refused before resolution.
	bad := [?]string{
		`,"variables":{"s":["write"]}`,
		`,"variables":{"s":[1]}`,
		`,"variables":{"s":{"a":1}}`,
		`,"variables":{"i":7}`,
		`,"variables":{"e":"yes"}`,
	}
	for extra in bad {
		body := envelope(q, extra)
		r := call(&api, body)
		testing.expect_value(t, r.err, gql.Exec_Error.None)
		testing.expect(t, r.resp.outcome != .Data && r.resp.outcome != .Partial)
		testing.expect(t, no_data(r.text))
		finish(&r)
		delete(body)
	}
}

@(test)
ungranted_and_denied_requests_fail_without_data :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	inspect, reader: Api
	testing.expect(t, init(&inspect, &c, sm.PROFILE_INSPECT))
	testing.expect(t, init(&reader, &c, sm.PROFILE_READER))
	Case :: struct {
		api:   ^Api,
		query: string,
		code:  gql.Error_Code,
	}
	cases := [?]Case {
		{&inspect, `{ serviceManifest(scopes: [read]) { rows { id } } }`, .Forbidden},
		{&inspect, `{ serviceManifest(id: "noko.document.detect") { rows { id } } }`, .Forbidden},
		{&reader, `{ serviceManifest(scopes: [discover], id: "noko.document.detect") { rows { id } } }`, .Forbidden},
		{&reader, `{ serviceManifest(scopes: [read, read]) { rows { id } } }`, .Forbidden},
		{&reader, `{ serviceManifest(scopes: []) { rows { id } } }`, .Forbidden},
		{&reader, `{ serviceManifest(id: "") { rows { id } } }`, .Forbidden},
		{&reader, `{ serviceManifest(id: "noko.missing") { rows { id } } }`, .Resolver},
		{&reader, `{ serviceManifest(id: "acme/command/list", executableOnly: true) { rows { id } } }`, .Resolver},
	}
	for cs in cases {
		body := envelope(cs.query)
		r := call(cs.api, body)
		testing.expect_value(t, r.err, gql.Exec_Error.None)
		testing.expect_value(t, r.resp.code, cs.code)
		testing.expect(t, no_data(r.text))
		finish(&r)
		delete(body)
	}
}

// -- document admission -----------------------------------------------------------

@(test)
documents_outside_the_contract_are_refused :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	Case :: struct {
		query: string,
		code:  gql.Error_Code,
	}
	cases := [?]Case {
		{`{ x: serviceManifest { revision } }`, .Unsupported},
		{`{ serviceManifest { r: revision } }`, .Unsupported},
		{`{ serviceManifest { ...F } } fragment F on ServiceManifest { revision }`, .Unsupported},
		{`{ serviceManifest { ... on ServiceManifest { revision } } }`, .Unsupported},
		{`{ serviceManifest @skip(if: false) { revision } }`, .Unsupported},
		{`{ serviceManifest { revision @include(if: true) } }`, .Unsupported},
		{`mutation { serviceManifest { revision } }`, .Unsupported},
		{`subscription { serviceManifest { revision } }`, .Unsupported},
		{`{ serviceManifest(id: """x""") { revision } }`, .Unsupported},
		{`{ serviceManifest { revision revision } }`, .Validation},
		{`{ serviceManifest { rows { id id } } }`, .Validation},
		{`{ serviceManifest { revision } serviceManifest { profile } }`, .Validation},
		{`{ serviceManifest { revision } } { serviceManifest { revision } }`, .Syntax},
		{`{ serviceManifest { revision }`, .Syntax},
		{`query A { serviceManifest { revision } } query B { serviceManifest { revision } }`, .Syntax},
	}
	for cs in cases {
		body := envelope(cs.query)
		r := call(&api, body)
		testing.expect_value(t, r.err, gql.Exec_Error.None)
		testing.expect_value(t, r.resp.outcome, gql.Outcome.Rejected)
		testing.expect_value(t, r.resp.code, cs.code)
		testing.expect(t, no_data(r.text))
		finish(&r)
		delete(body)
	}
}

@(test)
engine_validation_refuses_overrides_and_unknown_names :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	queries := [?]string {
		`{ serviceManifest { secret } }`,
		`{ serviceManifest { rows { path } } }`,
		`{ serviceManifest(profile: "reader") { revision } }`,
		`{ serviceManifest(grant: "read") { revision } }`,
		`{ serviceManifest(origin: "builtin") { revision } }`,
		`{ serviceManifest(path: "/") { revision } }`,
		`{ serviceManifest(scopes: [write]) { revision } }`,
		`{ serviceManifest(scopes: "read") { revision } }`,
		`{ serviceManifest(executableOnly: 1) { revision } }`,
		`{ serviceManifest(id: 5) { revision } }`,
		`{ serviceManifest }`,
		`{ other { revision } }`,
		`{ __schema { types { name } } }`,
	}
	for q in queries {
		body := envelope(q)
		r := call(&api, body)
		testing.expect_value(t, r.err, gql.Exec_Error.None)
		testing.expect_value(t, r.resp.outcome, gql.Outcome.Rejected)
		testing.expect(t, no_data(r.text))
		finish(&r)
		delete(body)
	}
}

@(test)
envelope_shapes_are_refused :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	Case :: struct {
		body: string,
		code: gql.Error_Code,
	}
	cases := [?]Case {
		{`[{"query":"{ serviceManifest { revision } }"}]`, .Bad_Request},
		{`{"query":"{ serviceManifest { revision } }","query":"{ serviceManifest { revision } }"}`, .Bad_Request},
		{`{"variables":{}}`, .Bad_Request},
		{`{}`, .Bad_Request},
		{`{"query":5}`, .Bad_Request},
		{`{"query":"{ serviceManifest { revision } }"} x`, .Bad_Request},
		{`{"query":"{ serviceManifest { revision } }"`, .Bad_Request},
		{`{"query":"{ serviceManifest { revision @skip } }"}`, .Unsupported},
		{`{"query":"{ serviceManifest { ...F } }"}`, .Unsupported},
		{`{"query":"{ serviceManifest { revision } }","extensions":{}}`, .Bad_Request},
		{`{"query":"{ serviceManifest { revision } }","operationName":"nope"}`, .Operation_Selection},
		{`not json`, .Bad_Request},
		{``, .Bad_Request},
	}
	for cs in cases {
		r := call(&api, cs.body)
		testing.expect_value(t, r.err, gql.Exec_Error.None)
		testing.expect(t, r.resp.outcome != .Data && r.resp.outcome != .Partial)
		testing.expect(t, no_data(r.text))
		// Codes decided by this package are exact. The engine owns the rest.
		if cs.code == .Unsupported || cs.code == .Bad_Request {testing.expect_value(t, r.resp.code, cs.code)}
		finish(&r)
	}
}

@(test)
comments_do_not_hide_or_trigger_the_gate :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_INSPECT))
	expect_ids(
		t,
		&api,
		"# @skip ... fragment x: y\n{ serviceManifest { # { alias: z\n revision } }",
		`{"data":{"serviceManifest":{"revision":"` + HEX_REV + `"}}}`,
	)
}

@(test)
scan_document_limits :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	build :: proc(b: ^strings.Builder, n: int) -> string {
		strings.builder_reset(b)
		strings.write_string(b, "{ f {")
		for i in 0 ..< n {
			strings.write_string(b, " f")
			strings.write_int(b, i)
		}
		strings.write_string(b, " } }")
		return strings.to_string(b^)
	}
	// One root plus 63 leaves is exactly 64 fields, one more is over.
	testing.expect_value(t, scan_document(build(&b, 62), SELECTIONS), Gate.Ok)
	testing.expect_value(t, scan_document(build(&b, 63), SELECTIONS), Gate.Ok)
	testing.expect_value(t, scan_document(build(&b, 64), SELECTIONS), Gate.Selections)

	nest :: proc(b: ^strings.Builder, levels: int) -> string {
		strings.builder_reset(b)
		for _ in 0 ..< levels {strings.write_string(b, "{ a ")}
		for _ in 0 ..< levels {strings.write_string(b, "}")}
		return strings.to_string(b^)
	}
	testing.expect_value(t, scan_document(nest(&b, MAX_LEVELS), SELECTIONS), Gate.Ok)
	testing.expect_value(t, scan_document(nest(&b, MAX_LEVELS + 1), SELECTIONS), Gate.Depth)
	testing.expect_value(t, scan_document("", SELECTIONS), Gate.Syntax)
	testing.expect_value(t, scan_document("{ a(b: {c: 1}) }", SELECTIONS), Gate.Unsupported)
	testing.expect_value(t, scan_document("{ a ^ }", SELECTIONS), Gate.Syntax)
	testing.expect_value(t, scan_document("{ a . }", SELECTIONS), Gate.Syntax)
}

// -- budgets --------------------------------------------------------------------------

@(test)
body_budget_is_exact :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_INSPECT))
	base := envelope(`{ serviceManifest { profile } }`)
	defer delete(base)
	exact := cat(base, spaces(BODY_BYTES - len(base)))
	testing.expect_value(t, len(exact), BODY_BYTES)
	r := call(&api, exact)
	testing.expect_value(t, r.resp.outcome, gql.Outcome.Data)
	finish(&r)

	over := cat(exact, " ")
	r = call(&api, over)
	testing.expect_value(t, r.err, gql.Exec_Error.None)
	testing.expect_value(t, r.resp.outcome, gql.Outcome.Rejected)
	testing.expect_value(t, r.resp.code, gql.Error_Code.Resource_Limit)
	testing.expect_value(t, r.resp.limit, gql.Limit_Kind.Body_Bytes)
	testing.expect(t, no_data(r.text))
	finish(&r)
}

@(test)
response_budget_is_exact_and_never_truncates :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	body := envelope(`{ serviceManifest { revision profile scopes rows { id version kind origin originDigest digest requiredScopes input output availability reason arguments { name type required repeatable min max choices } } } }`)
	defer delete(body)
	full := call(&api, body)
	defer finish(&full)
	testing.expect_value(t, full.resp.outcome, gql.Outcome.Data)
	size := len(full.resp.body)
	testing.expect(t, size > gql.MIN_RESPONSE_BYTES)

	lim := limits()
	lim.response_bytes = size
	r, err := execute_with(&api, principal(&api), transmute([]byte)body, lim, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, r.outcome, gql.Outcome.Data)
	testing.expect_value(t, string(r.body), string(full.resp.body))
	gql.destroy_response(&r, context.allocator)

	lim.response_bytes = size - 1
	r, err = execute_with(&api, principal(&api), transmute([]byte)body, lim, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, r.code, gql.Error_Code.Resource_Limit)
	testing.expect_value(t, r.limit, gql.Limit_Kind.Response_Bytes)
	testing.expect(t, no_data(string(r.body)))
	gql.destroy_response(&r, context.allocator)
}

@(test)
overflowing_values_fail_the_whole_answer :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	c.rows[2].version = 1 << 31
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	body := envelope(`{ serviceManifest { revision rows { id } } }`)
	defer delete(body)
	r := call(&api, body)
	testing.expect_value(t, r.resp.outcome, gql.Outcome.Failed)
	testing.expect_value(t, r.resp.code, gql.Error_Code.Resolver)
	testing.expect(t, no_data(r.text))
	finish(&r)

	c.rows[2].version = 2
	DETECT_ARGS[1].max = 1 << 31
	defer {DETECT_ARGS[1].max = 4}
	r = call(&api, body)
	testing.expect_value(t, r.resp.outcome, gql.Outcome.Failed)
	testing.expect(t, no_data(r.text))
	finish(&r)
}

// -- channel and ownership --------------------------------------------------------------

@(test)
foreign_principal_is_unauthenticated :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api, other: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	testing.expect(t, init(&other, &c, sm.PROFILE_READER))
	body := envelope(`{ serviceManifest { revision } }`)
	defer delete(body)
	forged := 7
	for who in ([?]rawptr{nil, principal(&other), rawptr(&forged)}) {
		resp, err := execute(&api, who, transmute([]byte)body)
		testing.expect_value(t, err, gql.Exec_Error.None)
		testing.expect_value(t, resp.code, gql.Error_Code.Unauthenticated)
		testing.expect(t, no_data(string(resp.body)))
		gql.destroy_response(&resp, context.allocator)
	}
	// The transport callback shape checks the same pair.
	resp, err := transport_execute(&api, principal(&api), transmute([]byte)body, {}, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, resp.outcome, gql.Outcome.Data)
	gql.destroy_response(&resp, context.allocator)
	resp, err = transport_execute(nil, principal(&api), transmute([]byte)body, {}, context.allocator)
	testing.expect_value(t, resp.code, gql.Error_Code.Unauthenticated)
	gql.destroy_response(&resp, context.allocator)
}

@(test)
init_refuses_unknown_profiles_and_nil_catalog :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, !init(&api, &c, "admin"))
	testing.expect(t, !init(&api, &c, ""))
	testing.expect(t, !init(&api, nil, sm.PROFILE_READER))
	testing.expect(t, !init(nil, &c, sm.PROFILE_READER))
	testing.expect_value(t, api.catalog, (^sm.Catalog)(nil))
	body := envelope(`{ serviceManifest { revision } }`)
	defer delete(body)
	resp, err := execute(&api, principal(&api), transmute([]byte)body)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, resp.code, gql.Error_Code.Unauthenticated)
	gql.destroy_response(&resp, context.allocator)
}

@(test)
response_does_not_borrow_request_or_catalog_bytes :: proc(t: ^testing.T) {
	c := hand_catalog()
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	body := envelope(`{ serviceManifest(id: "noko.status") { rows { id } } }`)
	r := call(&api, body)
	want, _ := strings.clone(r.text)
	defer delete(want)
	// Overwrite the request and the catalog the answer was built from.
	raw := transmute([]byte)body
	mem.set(raw_data(raw), 0xAA, len(raw))
	delete(body)
	sm.close(&c)
	testing.expect_value(t, string(r.resp.body), want)
	testing.expect_value(t, want, `{"data":{"serviceManifest":{"rows":[{"id":"noko.status"}]}}}`)
	finish(&r)
}

@(private = "file")
Fail_Alloc :: struct {
	inner:   mem.Allocator,
	count:   int,
	fail_at: int,
	fired:   bool,
}

@(private = "file")
fail_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Fail_Alloc)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {
			f.fired = true
			return nil, .Out_Of_Memory
		}
	}
	return f.inner.procedure(f.inner.data, mode, size, align, old, old_size, loc)
}

@(test)
allocation_failure_never_yields_partial_data :: proc(t: ^testing.T) {
	c := hand_catalog()
	defer sm.close(&c)
	api: Api
	testing.expect(t, init(&api, &c, sm.PROFILE_READER))
	body := envelope(`{ serviceManifest { revision scopes rows { id requiredScopes originDigest arguments { name choices } } } }`)
	defer delete(body)
	reached_end := false
	full, ferr := execute(&api, principal(&api), transmute([]byte)body)
	testing.expect_value(t, ferr, gql.Exec_Error.None)
	testing.expect_value(t, full.outcome, gql.Outcome.Data)
	defer gql.destroy_response(&full, context.allocator)
	for n in 1 ..< 4000 {
		f := Fail_Alloc{inner = context.allocator, fail_at = n}
		alloc := mem.Allocator{procedure = fail_proc, data = &f}
		resp, err := execute(&api, principal(&api), transmute([]byte)body, alloc)
		if f.fired {
			// A failed allocation that the allocator owner absorbs may still give the
			// complete answer. It is never a different or partial one.
			if err == .None && resp.outcome == .Data {
				testing.expect(t, string(resp.body) == string(full.body))
			} else {
				testing.expect(t, err != .None || resp.outcome != .Data)
				testing.expect(t, err != .None || no_data(string(resp.body)))
			}
		} else {
			testing.expect_value(t, err, gql.Exec_Error.None)
			testing.expect_value(t, resp.outcome, gql.Outcome.Data)
			reached_end = true
		}
		if err == .None {gql.destroy_response(&resp, alloc)}
		if reached_end {break}
	}
	testing.expect(t, reached_end)
}

// -- the real owner ------------------------------------------------------------------------

@(private = "file")
REAL_ALIAS := [1]string{"ls"}
@(private = "file")
REAL_CHILD := [1]string{"shared"}
@(private = "file")
REAL_OPS: [1]sm.External_Op

@(private = "file")
real_catalog :: proc() -> (c: sm.Catalog, ok: bool) {
	sources: [3]sm.Source
	sources[0] = sm.Source{key = "pkg", kind = .Package, id = "acme", version = "1.2.0", content = transmute([]byte)string("manifest"), children = REAL_CHILD[:]}
	sources[1] = sm.Source{key = "local", kind = .Local, id = "local", version = "0.1.0", content = transmute([]byte)string("local"), children = REAL_CHILD[:]}
	sources[2] = sm.Source{key = "shared", kind = .Package, id = "shared", version = "1.0.0", content = transmute([]byte)string("child")}
	REAL_OPS[0] = sm.External_Op{kind = .Command, name = "list", input = "list_request", output = "list_result", scopes = {.Read}, aliases = REAL_ALIAS[:]}
	sources[2].ops = REAL_OPS[:]
	pins: [2]sm.Pin
	for key, i in ([2]string{"pkg", "shared"}) {
		s := sources[0] if i == 0 else sources[2]
		d, found := sm.source_digest_of(sources[:], key)
		if !found {return {}, false}
		pins[i] = sm.Pin{key = key, kind = .Package, id = s.id, version = s.version, digest = d}
	}
	err: sm.Error
	c, err = sm.compile(sm.Input{platform = .Darwin, package_root = "pkg", local_root = "local", sources = sources[:], pins = pins[:]})
	return c, err == .None
}

@(test)
served_rows_equal_the_owner_decision_and_the_plain_json :: proc(t: ^testing.T) {
	c, ok := real_catalog()
	testing.expect(t, ok)
	defer sm.close(&c)
	reader, inspect: Api
	testing.expect(t, init(&reader, &c, sm.PROFILE_READER))
	testing.expect(t, init(&inspect, &c, sm.PROFILE_INSPECT))

	rows, err := sm.discover(&c, {.Discover, .Read}, {})
	testing.expect_value(t, err, sm.Error.None)
	defer delete(rows)
	testing.expect_value(t, len(rows), 3)

	body := envelope(`{ serviceManifest { revision rows { id originDigest digest availability } } }`)
	defer delete(body)
	r := call(&reader, body)
	defer finish(&r)
	testing.expect_value(t, r.resp.outcome, gql.Outcome.Data)

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	render_discover_json(&b, &c, rows, "reader", {.Discover, .Read})
	plain := strings.to_string(b)

	rev := hex_digest(c.revision)
	revision := cat(`"revision":"`, string(rev[:]), `"`)
	testing.expect(t, strings.contains(r.text, revision))
	testing.expect(t, strings.contains(plain, revision))
	lasts := [2]int{-1, -1}
	for ri in rows {
		row := c.rows[ri]
		od, dg := hex_digest(row.origin_digest), hex_digest(row.digest)
		id := cat(`"id":"`, row.id, `"`)
		for text, k in ([2]string{r.text, plain}) {
			at := strings.index(text, id)
			testing.expect(t, at > lasts[k])
			testing.expect(t, strings.contains(text, string(od[:])))
			testing.expect(t, strings.contains(text, string(dg[:])))
			lasts[k] = at
		}
	}
	// External declarations never become executable.
	testing.expect(t, strings.contains(r.text, `"availability":"declared"`))
	testing.expect(t, strings.contains(r.text, `"availability":"executable"`))
	testing.expect(t, strings.contains(plain, `"id":"shared/command/list"`))

	// Discovery alone sees none of the read rows.
	body2 := envelope(`{ serviceManifest { rows { id } } }`)
	defer delete(body2)
	r2 := call(&inspect, body2)
	defer finish(&r2)
	testing.expect_value(t, r2.text, `{"data":{"serviceManifest":{"rows":[]}}}`)
}
