#+test
package flowapi

// A2 exact and one-over limits, A4 Host authority, and A5 budget and
// pagination boundaries through the mounted engine. No socket, file, process
// or environment: the real transport is exercised by check.py (loopback).
// Every allocation goes through context.allocator or an injection wrapper so
// the test runner's leak and bad-free detection applies.

import "core:strings"
import "core:testing"
import gql "../../vendor/odin-graphql/graphql"
import "../../vendor/odin-graphql/graphql/transport"
import fg "../flowgraph"

@(private = "file")
repeat_string :: proc(b: ^strings.Builder, s: string, n: int) {
	for _ in 0 ..< n { strings.write_string(b, s) }
}

@(private = "file")
itoa :: proc(n: int) -> string {
	buf: [20]u8
	i := len(buf)
	v := n
	for {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 { break }
	}
	return strings.clone(string(buf[i:]), context.temp_allocator)
}

// ---------------------------------------------------------------------------
// A2 exact and one-over limits
// ---------------------------------------------------------------------------

@(private = "file")
expect_build :: proc(t: ^testing.T, json: string, accepted: bool, what: string) {
	snap: Snapshot
	err, _ := build_snapshot(transmute([]u8)json, &snap, context.allocator)
	if accepted {
		testing.expectf(t, err == .None, "%s: want accepted, got %v", what, err)
	} else {
		testing.expectf(t, err == .Rejected, "%s: want rejected, got %v", what, err)
		testing.expectf(t, snap.node_count == 0 && snap.step_count == 0, "%s: snapshot not cleared", what)
	}
}

@(test)
snapshot_explicit_limits_exact_and_one_over :: proc(t: ^testing.T) {
	// Explicit steps: 128 accepted, 129 refused.
	for count in ([]int{fg.MAX_STEPS, fg.MAX_STEPS + 1}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"id":"w","nodes":[{"id":"A"}],"steps":[`)
		for i in 0 ..< count {
			if i > 0 { strings.write_string(&sb, ",") }
			strings.write_string(&sb, `{"id":"s`)
			strings.write_int(&sb, i)
			strings.write_string(&sb, `","nodeId":"A"}`)
		}
		strings.write_string(&sb, `]}`)
		expect_build(t, strings.to_string(sb), count == fg.MAX_STEPS, "explicit steps")
	}
	// Identifier bytes: 128 accepted, 129 refused.
	for count in ([]int{fg.MAX_ID_BYTES, fg.MAX_ID_BYTES + 1}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"id":"w","nodes":[{"id":"`)
		repeat_string(&sb, "a", count)
		strings.write_string(&sb, `"}]}`)
		expect_build(t, strings.to_string(sb), count == fg.MAX_ID_BYTES, "id bytes")
	}
	// The bound counts decoded bytes: 128 escaped bytes are accepted.
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"id":"w","nodes":[{"id":"`)
		repeat_string(&sb, "\x5cu0061", fg.MAX_ID_BYTES)
		strings.write_string(&sb, `"}]}`)
		expect_build(t, strings.to_string(sb), true, "128 escaped id bytes")
	}
	// 129 escaped bytes are refused.
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"id":"w","nodes":[{"id":"`)
		repeat_string(&sb, "\x5cu0061", fg.MAX_ID_BYTES + 1)
		strings.write_string(&sb, `"}]}`)
		expect_build(t, strings.to_string(sb), false, "129 escaped id bytes")
	}
	// 129 escaped bytes are refused.
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"id":"w","nodes":[{"id":"`)
		repeat_string(&sb, `a`, fg.MAX_ID_BYTES + 1)
		strings.write_string(&sb, `"}]}`)
		expect_build(t, strings.to_string(sb), false, "129 escaped id bytes")
	}
	// Container depth: 64 accepted, 65 refused (the root object is depth 1).
	for depth in ([]int{fg.MAX_DEPTH, fg.MAX_DEPTH + 1}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"id":"w","nodes":[{"id":"A"}],"x":`)
		repeat_string(&sb, "[", depth - 1)
		repeat_string(&sb, "]", depth - 1)
		strings.write_string(&sb, `}`)
		expect_build(t, strings.to_string(sb), depth == fg.MAX_DEPTH, "depth")
	}
	// Input bytes: exactly 1 MiB accepted, one more refused.
	for size in ([]int{fg.MAX_INPUT_BYTES, fg.MAX_INPUT_BYTES + 1}) {
		head :: `{"id":"w","pad":"`
		tail :: `","nodes":[{"id":"A"}]}`
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, head)
		repeat_string(&sb, "x", size - len(head) - len(tail))
		strings.write_string(&sb, tail)
		testing.expect_value(t, len(strings.to_string(sb)), size)
		expect_build(t, strings.to_string(sb), size == fg.MAX_INPUT_BYTES, "input bytes")
	}
}

// ---------------------------------------------------------------------------
// A4 Host authority
// ---------------------------------------------------------------------------

@(test)
service_host_authority :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	body := transmute([]u8)string(`{"query":"{ metadata{nodeCount} }"}`)
	good :: "Bearer " + TOKEN
	allowed :: "127.0.0.1:8080"

	// Refused authorities never change the table.
	testing.expect(t, !service_set_authority(nil, allowed))
	testing.expect(t, !service_set_authority(s, ""))
	testing.expect(t, !service_set_authority(s, "127.0.0.1:80800000000000000000000000000000"))

	// Before the host knows its port, Host is not checked.
	pre_headers := []transport.Header{{"Authorization", good}}
	resp0, st0 := service_execute(s, pre_headers, body, context.allocator)
	testing.expect_value(t, st0, Exec_Status.Ok)
	gql.destroy_response(&resp0, context.allocator)

	testing.expect(t, service_set_authority(s, allowed))
	cases := [?]struct {
		name:    string,
		headers: []transport.Header,
		allow:   bool,
	} {
		{"valid", {{"Authorization", good}, {"Host", allowed}}, true},
		{"mixed-case names", {{"aUtHoRiZaTiOn", good}, {"hOsT", allowed}}, true},
		{"missing host", {{"Authorization", good}}, false},
		{"localhost", {{"Authorization", good}, {"Host", "localhost:8080"}}, false},
		{"wrong port", {{"Authorization", good}, {"Host", "127.0.0.1:8081"}}, false},
		{"no port", {{"Authorization", good}, {"Host", "127.0.0.1"}}, false},
		{"other address", {{"Authorization", good}, {"Host", "127.0.0.2:8080"}}, false},
		{"empty host", {{"Authorization", good}, {"Host", ""}}, false},
		{"padded host", {{"Authorization", good}, {"Host", " " + allowed}}, false},
		{"longer port", {{"Authorization", good}, {"Host", allowed + "0"}}, false},
		{"duplicate host", {{"Authorization", good}, {"Host", allowed}, {"host", allowed}}, false},
		{"duplicate host mixed", {{"Authorization", good}, {"Host", allowed}, {"HOST", "evil.example"}}, false},
		{"foreign host first", {{"Host", "evil.example"}, {"Authorization", good}}, false},
		// Non-ASCII look-alike names never fold to the header names.
		{"non-ascii host name", {{"Authorization", good}, {"hoſt", allowed}}, false},
		{"non-ascii authorization name", {{"Authorizatıon", good}, {"Host", allowed}}, false},
	}
	for c in cases {
		resp, st := service_execute(s, c.headers, body, context.allocator)
		if c.allow {
			testing.expectf(t, st == .Ok, "%s: %v", c.name, st)
			gql.destroy_response(&resp, context.allocator)
		} else {
			testing.expectf(t, st == .Unauthenticated, "%s: %v", c.name, st)
		}
	}
	testing.expect_value(t, service_resolver_calls(s), 3) // one before the authority, two allowed rows
}

@(test)
ascii_fold_is_ascii_only :: proc(t: ^testing.T) {
	testing.expect(t, ascii_fold_equal("Authorization", "authorization"))
	testing.expect(t, ascii_fold_equal("HOST", "host"))
	testing.expect(t, !ascii_fold_equal("Hosts", "host"))
	testing.expect(t, !ascii_fold_equal("", "host"))
	testing.expect(t, !ascii_fold_equal("hoſt", "host")) // long s
	testing.expect(t, !ascii_fold_equal("Kost", "host")) // Kelvin sign
	testing.expect(t, !ascii_fold_equal("hos\x14", "host"))
	testing.expect(t, !ascii_fold_equal("HOS@", "host"))
}

// ---------------------------------------------------------------------------
// A5 budgets and pagination through the mounted engine
// ---------------------------------------------------------------------------

@(private = "file")
Probe :: struct {
	st:      Exec_Status,
	outcome: gql.Outcome,
	code:    gql.Error_Code,
	limit:   gql.Limit_Kind,
	size:    int,
	text:    string, // kept only for small bodies
}

@(private = "file")
probe :: proc(s: Service, body: string) -> Probe {
	resp, st := service_execute(s, bearer_headers(TOKEN), transmute([]u8)body, context.allocator)
	p := Probe{st = st}
	if st != .Ok { return p }
	p.outcome, p.code, p.limit, p.size = resp.outcome, resp.code, resp.limit, len(resp.body)
	if len(resp.body) <= 8192 { p.text = strings.clone(string(resp.body), context.temp_allocator) }
	gql.destroy_response(&resp, context.allocator)
	return p
}

@(private = "file")
expect_limit :: proc(t: ^testing.T, p: Probe, kind: gql.Limit_Kind, what: string) {
	testing.expectf(t, p.st == .Ok, "%s: status %v", what, p.st)
	testing.expectf(t, p.code == .Resource_Limit && p.limit == kind, "%s: code %v limit %v", what, p.code, p.limit)
}

@(private = "file")
expect_not_limit :: proc(t: ^testing.T, p: Probe, kind: gql.Limit_Kind, what: string) {
	testing.expectf(t, p.st == .Ok, "%s: status %v", what, p.st)
	testing.expectf(t, !(p.code == .Resource_Limit && p.limit == kind), "%s: unexpectedly limited by %v", what, p.limit)
}

// {"query":"<q>"} with `pad` spaces before the closing brace.
@(private = "file")
padded_body :: proc(query_text: string, pad: int) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"query":"`)
	strings.write_string(&sb, query_text)
	strings.write_string(&sb, `"`)
	repeat_string(&sb, " ", pad)
	strings.write_string(&sb, `}`)
	return strings.to_string(sb)
}

@(test)
budget_body_bytes_boundary :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	base := padded_body("{ metadata{nodeCount} }", 0)
	for size in ([]int{32768, 32769}) {
		body := padded_body("{ metadata{nodeCount} }", size - len(base))
		testing.expect_value(t, len(body), size)
		p := probe(s, body)
		if size == 32768 {
			testing.expect_value(t, p.outcome, gql.Outcome.Data)
			testing.expect_value(t, p.text, `{"data":{"metadata":{"nodeCount":3}}}`)
		} else {
			expect_limit(t, p, .Body_Bytes, "body one over")
			testing.expect_value(t, service_resolver_calls(s), 1) // only the accepted one ran
		}
	}
}

@(test)
budget_document_bytes_boundary :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	for size in ([]int{8192, 8193}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, "{ metadata{nodeCount} ")
		repeat_string(&sb, " ", size - len("{ metadata{nodeCount} }"))
		strings.write_string(&sb, "}")
		testing.expect_value(t, len(strings.to_string(sb)), size)
		p := probe(s, padded_body(strings.to_string(sb), 0))
		if size == 8192 {
			testing.expect_value(t, p.outcome, gql.Outcome.Data)
		} else {
			expect_limit(t, p, .Document_Bytes, "document one over")
		}
	}
}

@(test)
budget_depth_boundary :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	// An unused variable value nested k arrays deep: depth 12 is the last
	// accepted level; the 13th is refused before any resolver runs.
	for k in ([]int{12, 13}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"query":"{ metadata{nodeCount} }","variables":{"v":`)
		repeat_string(&sb, "[", k)
		repeat_string(&sb, "]", k)
		strings.write_string(&sb, `}}`)
		before := service_resolver_calls(s)
		p := probe(s, strings.to_string(sb))
		if k == 12 {
			expect_not_limit(t, p, .Depth, "depth 12")
			testing.expect_value(t, p.outcome, gql.Outcome.Data)
		} else {
			expect_limit(t, p, .Depth, "depth 13")
			testing.expect_value(t, service_resolver_calls(s), before)
		}
	}
}

@(test)
budget_alias_and_fragment_boundaries :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	for n in ([]int{32, 33}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, "{ metadata{")
		for i in 0 ..< n {
			strings.write_string(&sb, " a")
			strings.write_int(&sb, i)
			strings.write_string(&sb, ":nodeCount")
		}
		strings.write_string(&sb, " } }")
		p := probe(s, padded_body(strings.to_string(sb), 0))
		if n == 32 {
			testing.expect_value(t, p.outcome, gql.Outcome.Data)
		} else {
			expect_limit(t, p, .Aliases, "33 aliases")
		}
	}
	for n in ([]int{32, 33}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, "{ metadata{")
		repeat_string(&sb, " ...F", n)
		strings.write_string(&sb, " } } fragment F on Metadata{nodeCount}")
		p := probe(s, padded_body(strings.to_string(sb), 0))
		if n == 32 {
			testing.expect_value(t, p.outcome, gql.Outcome.Data)
			testing.expect_value(t, p.text, `{"data":{"metadata":{"nodeCount":3}}}`)
		} else {
			expect_limit(t, p, .Fragment_Expansions, "33 expansions")
		}
	}
}

@(private = "file")
many_nodes_json :: proc(count: int) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"id":"w","nodes":[`)
	for i in 0 ..< count {
		if i > 0 { strings.write_string(&sb, ",") }
		strings.write_string(&sb, `{"id":"n`)
		strings.write_int(&sb, i)
		strings.write_string(&sb, `"}`)
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}

@(test)
budget_root_fields_and_result_ceiling :: proc(t: ^testing.T) {
	s, ok := make_service(t, many_nodes_json(40))
	if !ok { return }
	defer service_destroy(&s)
	for roots in ([]int{8, 9}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, "{")
		for i in 0 ..< roots {
			strings.write_string(&sb, " r")
			strings.write_int(&sb, i)
			strings.write_string(&sb, ":nodes(offset:0,limit:32){index stepCount}")
		}
		strings.write_string(&sb, " }")
		before := service_resolver_calls(s)
		p := probe(s, padded_body(strings.to_string(sb), 0))
		if roots == 8 {
			// 8 roots x (1 list + 32 rows x (1 object + 2 scalars)) = 776 nodes.
			testing.expect_value(t, p.outcome, gql.Outcome.Data)
			testing.expect_value(t, service_resolver_calls(s) - before, 8)
		} else {
			expect_limit(t, p, .Root_Fields, "9 roots")
			testing.expect_value(t, service_resolver_calls(s) - before, 0)
		}
	}
}

@(private = "file")
response_query :: proc(row_pad, root_pad: int) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{")
	for i in 0 ..< 8 {
		strings.write_string(&sb, " r")
		strings.write_int(&sb, i)
		if i == 0 { repeat_string(&sb, "z", root_pad) }
		strings.write_string(&sb, ":nodes(offset:0,limit:32){q")
		repeat_string(&sb, "p", row_pad)
		strings.write_string(&sb, ":index stepCount}")
	}
	strings.write_string(&sb, " }")
	return padded_body(strings.to_string(sb), 0)
}

@(test)
budget_response_bytes_boundary :: proc(t: ^testing.T) {
	s, ok := make_service(t, many_nodes_json(40))
	if !ok { return }
	defer service_destroy(&s)
	// Eight 32-row roots. A character of row padding adds 8 x 32 response
	// bytes; a character of root padding adds exactly one.
	last_ok := -1
	for row_pad in 0 ..< 400 {
		p := probe(s, response_query(row_pad, 0))
		if p.outcome != .Data {
			expect_limit(t, p, .Response_Bytes, "first oversized response")
			break
		}
		last_ok = row_pad
	}
	testing.expect(t, last_ok >= 0)
	if last_ok < 0 { return }
	// Walk the root padding one byte at a time: exactly 65536 is accepted and
	// the next byte is refused.
	exact := -1
	for root_pad in 0 ..< 300 {
		p := probe(s, response_query(last_ok, root_pad))
		if p.outcome != .Data {
			testing.expectf(t, exact == root_pad - 1, "rejection at pad %d, exact 65536 at pad %d", root_pad, exact)
			expect_limit(t, p, .Response_Bytes, "65537 bytes")
			break
		}
		testing.expectf(t, p.size <= 65536, "accepted a %d-byte response", p.size)
		if p.size == 65536 { exact = root_pad }
	}
	testing.expect(t, exact >= 0)
}

@(private = "file")
chain_json :: proc(nodes, edges: int) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"id":"w","nodes":[`)
	for i in 0 ..< nodes {
		if i > 0 { strings.write_string(&sb, ",") }
		strings.write_string(&sb, `{"id":"n`)
		strings.write_int(&sb, i)
		strings.write_string(&sb, `"}`)
	}
	strings.write_string(&sb, `],"transitions":[`)
	for k in 0 ..< edges {
		if k > 0 { strings.write_string(&sb, ",") }
		strings.write_string(&sb, `{"fromStepId":"n`)
		strings.write_int(&sb, k % nodes)
		strings.write_string(&sb, `","target":{"kind":"local","toStepId":"n`)
		strings.write_int(&sb, (k + 1) % nodes)
		strings.write_string(&sb, `"}}`)
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}

@(private = "file")
check_pages :: proc(t: ^testing.T, nodes, edges: int) {
	s, ok := make_service(t, chain_json(nodes, edges))
	if !ok { return }
	defer service_destroy(&s)
	im := impl_of(s)
	testing.expect_value(t, im.snap.edge_count, edges)
	seen := 0
	for offset := 0; offset <= edges; offset += 32 {
		q := strings.concatenate({`{"query":"{ d: dependencies(offset:`, itoa(offset), `,limit:32){fromStep toStep} }"}`}, context.temp_allocator)
		p := probe(s, q)
		count := min(32, edges - offset)
		want: strings.Builder
		strings.builder_init(&want, context.temp_allocator)
		strings.write_string(&want, `{"data":{"d":[`)
		for i in 0 ..< count {
			if i > 0 { strings.write_string(&want, ",") }
			strings.write_string(&want, `{"fromStep":`)
			strings.write_int(&want, im.snap.edge_from[offset + i])
			strings.write_string(&want, `,"toStep":`)
			strings.write_int(&want, im.snap.edge_to[offset + i])
			strings.write_string(&want, `}`)
		}
		strings.write_string(&want, `]}}`)
		testing.expectf(t, p.text == strings.to_string(want), "offset %d: %s", offset, p.text)
		seen += count
	}
	testing.expect_value(t, seen, edges) // the pages concatenate to every edge exactly once
	// The terminal page is empty; one past it is refused without a resolver.
	end_q := strings.concatenate({`{"query":"{ d: dependencies(offset:`, itoa(edges), `,limit:32){fromStep} }"}`}, context.temp_allocator)
	testing.expect_value(t, probe(s, end_q).text, `{"data":{"d":[]}}`)
	before := service_resolver_calls(s)
	past_q := strings.concatenate({`{"query":"{ d: dependencies(offset:`, itoa(edges + 1), `,limit:1){fromStep} }"}`}, context.temp_allocator)
	testing.expect(t, strings.contains(probe(s, past_q).text, `"errors"`))
	testing.expect_value(t, service_resolver_calls(s), before)
}

@(test)
pagination_concatenates_over_many_pages :: proc(t: ^testing.T) {
	check_pages(t, 5, 33) // 32 + 1
	check_pages(t, 71, 70) // 32 + 32 + 6
	check_pages(t, 128, 1024) // 32 full pages and the empty terminal page
}

@(test)
pagination_empty_lists :: proc(t: ^testing.T) {
	s, ok := make_service(t, `{"id":"w","nodes":[{"id":"A"}]}`)
	if !ok { return }
	defer service_destroy(&s)
	meta := probe(s, `{"query":"{ metadata{dependencyCount diagnosticCount} }"}`)
	testing.expect_value(t, meta.text, `{"data":{"metadata":{"dependencyCount":0,"diagnosticCount":0}}}`)
	for root in ([]string{"dependencies", "diagnostics"}) {
		field := "fromStep" if root == "dependencies" else "stepIndex"
		for limit in ([]string{"1", "32"}) {
			q := strings.concatenate({`{"query":"{ l: `, root, `(offset:0,limit:`, limit, `){`, field, `} }"}`}, context.temp_allocator)
			testing.expect_value(t, probe(s, q).text, `{"data":{"l":[]}}`)
		}
		before := service_resolver_calls(s)
		bad := strings.concatenate({`{"query":"{ l: `, root, `(offset:1,limit:1){`, field, `} }"}`}, context.temp_allocator)
		testing.expect(t, strings.contains(probe(s, bad).text, `"errors"`))
		testing.expect_value(t, service_resolver_calls(s), before)
	}
}
