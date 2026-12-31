#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import q "../../agentquota"
import lw "../../localweb"
import "../../quotacli"
import qq "../../quotaquery"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
request_for :: proc(web: ^Web_Quota, attempt: ^lw.Graphql_Attempt, body: string) -> webhost.Graphql_Request {
	attempt^ = {phase = .Dispatched, cap = 32768, received = u64(len(body))}
	return {
		body = transmute([]u8)body, port = 8891, profile = web.profile, ctx = web, attempt = attempt,
		process_read = true, check = proc(_: rawptr) -> webhost.Graphql_Liveness {return .Live},
		remaining_ms = 15000,
	}
}

@(test)
web_quota_mount_rejects_invalid_and_unsized_requests_before_native_entry :: proc(t: ^testing.T) {
	web := Web_Quota{profile = "local"}
	attempt: lw.Graphql_Attempt
	limits := instance_limits()
	for body in ([?]string{
		`{`,
		`{"query":"{ subscriptionUsage(profile:12,vendor:\"muse-acp\",source:\"allowance\") }"}`,
		`{"query":"{ x:subscriptionUsage(profile:\"blue\",vendor:\"muse-acp\",source:\"allowance\") }"}`,
		`{"query":"{ subscriptionUsage(profile:\"blue\",vendor:\"muse-acp\",source:\"allowance\") @skip(if:true) }"}`,
		`{"query":"{ subscriptionUsage(profile:\"blue\",vendor:\"muse-acp\",source:\"allowance\",executable:\"/private/marker\") }"}`,
	}) {
		request := request_for(&web, &attempt, body)
		reply, ok := web_quota_execute(&request, limits, context.allocator)
		defer delete(reply)
		testing.expect(t, ok && strings.has_prefix(string(reply), `{"errors":[`))
		testing.expect_value(t, attempt.reads, u8(0))
	}

	body :: `{"query":"{ subscriptionUsage(profile:\"blue\",vendor:\"muse-acp\",source:\"allowance\") }"}`
	pinched := limits
	pinched.response_bytes = gql.MIN_RESPONSE_BYTES
	request := request_for(&web, &attempt, body)
	reply, ok := web_quota_execute(&request, pinched, context.allocator)
	defer delete(reply)
	testing.expect(t, !ok && len(reply) == 0)
	testing.expect_value(t, attempt.reads, u8(0))

	request = request_for(&web, &attempt, body)
	request.process_read = false
	ungranted, answered := web_quota_execute(&request, limits, context.allocator)
	defer delete(ungranted)
	testing.expect(t, !answered && len(ungranted) == 0)
	testing.expect_value(t, attempt.reads, u8(0))
}

@(private = "file")
Graphql_Value_Test :: struct {
	view: qq.View,
	storage: Quota_Graphql_Storage,
}

@(test)
web_quota_graphql_json_matches_the_sample_at_integer_boundaries :: proc(t: ^testing.T) {
	digits := q.Optional_U64{true, qq.MAX_MEASURE}
	reset := q.Optional_U64{true, qq.MAX_EPOCH_MS}
	s := q.Snapshot{
		key = {route = .Codex, source = .Wham, transport = .Process, account = 9, generation = 1},
		observed_ms = 1, received_ms = 1, freshness = .Fresh,
		earliest_reset_ms = reset, any_limit_hit = true, window_count = 2,
		windows = {
			{name = .Primary, duration_seconds = {true, 2147483648}, used_percent = digits,
			 remaining_percent = {true, 0}, hit = true, reset_ms = reset},
			{name = .Secondary, duration_seconds = {true, u64(max(u32))}, used_percent = {true, 0},
			 remaining_percent = {true, qq.PERCENT_FULL}},
		},
		credits = {present = true, unit = .Provider_Credits, enabled = {true, false}, balance = digits},
	}
	for credit_only in ([2]bool{false, true}) {
		head := qq.Headroom{present = true, remaining_denominator = qq.PERCENT_FULL, rate_limited = true, reset_ms = reset}
		if credit_only {
			s.window_count, s.any_limit_hit, s.earliest_reset_ms = 0, false, {}
			head = {}
		}
		view, viewed := qq.view({code = .Ok, snapshot = s, headroom = head})
		if !testing.expect(t, viewed) {return}
		fixture := Graphql_Value_Test{view = view}
		roots := [1]gql.Root{{
			name = "subscriptionUsage", result = gql.ty_nn("JSON"),
			resolve = proc(host, _: rawptr, _: gql.Op_Kind, _: string, _: gql.Value, _: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
				f := (^Graphql_Value_Test)(host)
				value, ok := graphql_value(f.view, &f.storage)
				return value, .None if ok else .Failed
			},
		}}
		allow := proc(_: rawptr, _: rawptr, _: gql.Op_Kind, _: string, _: gql.Value) -> gql.Decision {return .Allow}
		limits := instance_limits()
		mount, err := gql.mount({queries = roots[:]}, allow, &fixture, limits)
		if !testing.expect_value(t, err, gql.Config_Error.None) {return}
		body: string = `{"query":"{ subscriptionUsage }"}`
		response, ran := gql.execute_single_json(&mount, &fixture, transmute([]u8)body, limits, context.allocator)
		defer gql.destroy_response(&response, context.allocator)
		if !testing.expect_value(t, ran, gql.Exec_Error.None) {return}
		variant := `,"headroom":{"remaining_numerator":0,"remaining_denominator":100000000,"rate_limited":true,"reset_ms":253402300799999}}}}`
		if credit_only {variant = `,"headroom":null}}}`}
		staged: [4096]u8
		sample, fits := quotacli.render(staged[:], s)
		if !testing.expect(t, fits && len(sample) > 1) {return}
		text := string(response.body)
		// Compare raw spans, with no JSON parse and re-encode.
		status_label := `"limit_hit","sample":`
		if credit_only {status_label = `"available","sample":`}
		root := `{"data":{"subscriptionUsage":{"vendor":"codex","status":`
		if !testing.expect(t, strings.has_prefix(text, root)) {return}
		text = text[len(root):]
		if !testing.expect(t, strings.has_prefix(text, status_label)) {return}
		text = text[len(status_label):]
		sample = sample[:len(sample)-1]
		if !testing.expect(t, len(text) >= len(sample)) {return}
		testing.expect_value(t, text[:len(sample)], string(sample))
		testing.expect_value(t, text[len(sample):], variant)

		for overflow in ([2]u64{qq.MAX_MEASURE + 1, max(u64)}) {
			view.snapshot.credits.balance.value = overflow
			_, ok := graphql_value(view, &fixture.storage)
			testing.expect(t, !ok)
		}
	}
}
