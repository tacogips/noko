package main

import operator "../../../odin/operator"

LEAF :: #load("../fixtures/leaf.txt", string)
LISTING :: "Subscription queries:\n" + LEAF
SERVE :: #load("../fixtures/serve-quota.txt", string)

EXPECTED :: operator.Query_Entry{
	key       = .Subscription_Usage,
	group     = .Subscription_Queries,
	id        = "noko.ai.subscription-usage",
	effect    = {.Reads_Profile, .Reads_Local, .Launches},
	grant     = .Launch,
	result    = .Json,
	label     = "read subscription usage as JSON",
	syntax    = "noko ai subscription-usage --profile-dir ROOT --profile NAME --vendor V --source S --quota-grant-fd N [--protocol-version 1.0] [--executable EXE]",
	example   = `noko ai subscription-usage --profile-dir "$ROOT" --profile blue --vendor muse-acp --source allowance --quota-grant-fd 3`,
	effect_in = "reads profile and local files and launches one authorized bridge",
	condition = "--quota-grant-fd N (3..2147483647) requires a matching inherited private pipe grant. For isolated service mode see noko serve --help --quota",
	offline   = "noko ai subscription-usage --help",
	limit     = "grant 65536 bytes in 1000 ms, attempt up to 10000 ms subject to earlier deadlines, max age 300000 ms, sample 4096 bytes, value 8192 bytes, output 1000 ms",
}

check_metadata :: proc() {
	assert(operator.query_count() == 1)
	at, at_ok := operator.query_at(0)
	typed, typed_ok := operator.query_by_id(.Subscription_Usage)
	named, named_ok := operator.query_lookup(EXPECTED.id)
	assert(at_ok && typed_ok && named_ok)
	assert(at == EXPECTED && typed == at && named == at)

	for position in ([?]int{-1, 1, 72, 181, 216, 217, max(int)}) {
		entry, found := operator.query_at(position)
		assert(!found && entry == {})
	}
	for key in ([?]operator.Query_ID{.Invalid, operator.Query_ID(2), operator.Query_ID(255)}) {
		entry, found := operator.query_by_id(key)
		assert(!found && entry == {})
	}
	for id in ([?]string{
		"", "subscription-usage", "ai.subscription-usage", "NOKO.AI.SUBSCRIPTION-USAGE",
		" noko.ai.subscription-usage ", "noko.ai.subscription", "xnoko.ai.subscription-usage",
		"noko.ai.subscription-usage.extra", "noko.ai.subscription-usage\x00", "noko.ai.\x00subscription-usage",
	}) {
		entry, found := operator.query_lookup(id)
		assert(!found && entry == {})
	}
}

check_catalogs :: proc() {
	assert(operator.count() == 181)
	_, overflow := operator.at(181)
	assert(!overflow)
	quota, quota_ok := operator.at(72)
	assert(quota_ok && quota.id == "noko.ai.quota" && quota.group == .Quota && quota.grant == .None)
	for i in 0..<181 {
		old, exists := operator.at(i)
		assert(exists && old.index == i)
		query, found := operator.query_lookup(old.id)
		assert(!found && query == {})
	}

	assert(operator.service_count() == 36)
	for i in 0..<36 {
		old, exists := operator.service_at(i)
		assert(exists && old.index == 181 + i)
		query, found := operator.query_lookup(old.id)
		assert(!found && query == {})
	}

	_, core := operator.lookup(EXPECTED.id)
	_, service := operator.service_lookup(EXPECTED.id)
	assert(!core && !service)
	buf: [2048]u8
	core_text, core_ok := operator.render_operation(EXPECTED.id, buf[:])
	service_text, service_ok := operator.render_service(EXPECTED.id, buf[:])
	assert(!core_ok && core_text == nil && !service_ok && service_text == nil)
}

leaf :: proc "contextless" (storage: []u8) -> ([]u8, bool) {
	return operator.render_query(.Subscription_Usage, storage)
}

check_buffers :: proc(want: string, render: proc "contextless" ([]u8) -> ([]u8, bool)) {
	out, ok := render(nil)
	assert(!ok && out == nil)

	guard :: u8(0xa5)
	for size in ([?]int{0, len(want) - 1, len(want), len(want) + 1}) {
		buf: [len(LISTING) + 3]u8
		for &b in buf {b = guard}
		storage := buf[1:1+size]
		out, ok = render(storage)
		if size < len(want) {
			assert(!ok && out == nil)
			for b in buf {assert(b == guard)}
		} else {
			assert(ok && string(out) == want && len(out) == len(want))
			assert(raw_data(out) == raw_data(storage))
			assert(buf[0] == guard)
			for b in buf[1+len(want):] {assert(b == guard)}
		}
	}
}

check_invalid_render :: proc() {
	buf: [len(LISTING)]u8
	for key in ([?]operator.Query_ID{.Invalid, operator.Query_ID(255)}) {
		for &b in buf {b = 0xa5}
		out, ok := operator.render_query(key, buf[:])
		assert(!ok && out == nil)
		for b in buf {assert(b == 0xa5)}
	}
}

check_help_argv :: proc() {
	assert(operator.ai_query_help({"--help", "--queries"}) == .Listing)
	assert(operator.ai_query_help({"subscription-usage", "--help"}) == .Leaf)
	assert(operator.ai_query_help({"subscription-usage", "-h"}) == .Leaf)
	assert(operator.serve_query_help({"--help", "--quota"}) == .Serve)
	assert(operator.QUOTA_SERVE_HELP == SERVE)

	for tail in ([?][]string{
		{"--queries"}, {"-h", "--queries"}, {"--queries", "--help"}, {"--help", "--queries=1"},
		{"--help", "--queries", "extra"}, {"--help", "--queries", "--queries"},
		{"subscription-usage", "--help", "-h"}, {"subscription-usage", "--help=1"},
		{"subscription-usage", "--quota-grant-fd", "3", "--help"},
	}) {
		assert(operator.ai_query_help(tail) == .Usage)
	}
	for tail in ([?][]string{
		{"--quota"}, {"-h", "--quota"}, {"--quota", "--help"}, {"--help", "--quota=1"},
		{"--help", "--quota", "extra"}, {"--help", "--quota", "--quota"},
		{"--graphql-quota-fd=3", "--help", "--quota"},
	}) {
		assert(operator.serve_query_help(tail) == .Usage)
	}
	for tail in ([?][]string{{}, {"--help"}, {"-h"}, {"quota", "--help"}, {"run", "--", "--queries"}}) {
		assert(operator.ai_query_help(tail) == .Pass)
	}
	for tail in ([?][]string{{}, {"--help"}, {"-h"}, {"status", "--help"}, {"client", "--quota"}}) {
		assert(operator.serve_query_help(tail) == .Pass)
	}
	assert(operator.ai_query_help({"subscription-usage", "--profile-dir", "/private/fixture", "--profile", "blue",
		"--vendor", "muse-acp", "--source", "allowance", "--quota-grant-fd", "3"}) == .Pass)
}

main :: proc() {
	check_metadata()
	check_catalogs()
	check_buffers(LEAF, leaf)
	check_buffers(LISTING, operator.render_queries)
	check_invalid_render()
	check_help_argv()
}
