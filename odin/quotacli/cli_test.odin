#+test
package quotacli

import "core:mem"
import "core:strings"
import "core:testing"
import q "../agentquota"

UTC :: 1_000_000

Fake :: struct {
	input:      []u8,
	pos, chunk: int,
	tail:       Io_Status,
	out, err:   [dynamic]u8,
	reads:      int,
	step, tick: u64,
	utc:        u64,
	write_max:  int,
	fail_write: bool,
	bad_clock:  bool,
}

fake_sample :: proc(ctx: rawptr) -> (u64, u64, bool) {
	f := (^Fake)(ctx)
	f.tick += 1
	return 1 + f.tick * f.step, f.utc, !f.bad_clock
}

fake_read :: proc(ctx: rawptr, buf: []u8, wait_ms: u64) -> (int, Io_Status) {
	f := (^Fake)(ctx)
	f.reads += 1
	rest := len(f.input) - f.pos
	if rest <= 0 { return 0, f.tail }
	n := min(rest, len(buf))
	if f.chunk > 0 { n = min(n, f.chunk) }
	copy(buf[:n], f.input[f.pos:f.pos + n])
	f.pos += n
	return n, .Ok
}

fake_write :: proc(ctx: rawptr, stream: Stream, data: []u8, wait_ms: u64) -> (int, Io_Status) {
	f := (^Fake)(ctx)
	if f.fail_write { return 0, .Failed }
	n := len(data)
	if f.write_max > 0 { n = min(n, f.write_max) }
	if stream == .Out { append(&f.out, ..data[:n]) } else { append(&f.err, ..data[:n]) }
	return n, .Ok
}

make_fake :: proc(input: string) -> Fake {
	return Fake{input = transmute([]u8)input, tail = .Eof, utc = UTC}
}

drop :: proc(f: ^Fake) {
	delete(f.out)
	delete(f.err)
}

exec :: proc(f: ^Fake, args: []string, allocator := context.allocator) -> int {
	host := Host{ctx = f, clock = q.Clock{ctx = f, sample = fake_sample}, read = fake_read, write = fake_write}
	return run(args, host, allocator)
}

CLAUDE_IN :: `{"five_hour":{"utilization":0},"seven_day":{"utilization":125}}`
CLAUDE_OUT :: `{"route":"claude","source":"oauth","observed_ms":1000000,"received_ms":1000000,"freshness":"fresh","any_limit_hit":true,"earliest_reset_ms":null,"windows":[{"name":"five_hour","duration_seconds":18000,"used_percent":0,"remaining_percent":100000000,"hit":false,"reset_ms":null,"expired":null},{"name":"seven_day","duration_seconds":604800,"used_percent":125000000,"remaining_percent":0,"hit":true,"reset_ms":null,"expired":null}],"credits":null}` + "\n"

CLAUDE := []string{"--route", "claude", "--source", "oauth"}

@(test)
parse_accepts_either_order_and_rejects_the_rest :: proc(t: ^testing.T) {
	p := parse({"--route", "claude", "--source", "oauth"})
	testing.expect(t, p.kind == .Run && p.route == .Claude && p.source == .OAuth)
	p = parse({"--source", "text", "--route", "kiro"})
	testing.expect(t, p.kind == .Run && p.route == .Kiro && p.source == .Text)
	testing.expect(t, parse({"--help"}).kind == .Help && parse({"-h"}).kind == .Help)
	bad := [][]string{
		{}, {"--route"}, {"--route", "claude"}, {"--route", "claude", "--route", "claude"},
		{"--route", "Claude", "--source", "oauth"}, {"--route", "claude", "--source", "OAuth"},
		{"--route", "claude", "--source", "oauth", "extra"}, {"--route=claude", "--source=oauth"},
		{"--help", "--route", "claude"}, {"--route", "", "--source", "oauth"}, {"--route", "claude", "--source", "bogus"},
		{"--source", "oauth", "--source", "oauth"}, {"--help", "x"}, {"-h", "-h"},
	}
	for args in bad {
		testing.expectf(t, parse(args).kind == .Usage, "%v must be usage", args)
	}
}

@(test)
publication_requires_every_guard :: proc(t: ^testing.T) {
	good := Publication{ticket_ok = true, agree = true, code = .Ok, cleanup_clear = true, key_ok = true, freshness = .Fresh, window_count = 1}
	testing.expect(t, publish_allowed(good))
	stale := good
	stale.freshness = .Stale
	testing.expect(t, publish_allowed(stale))
	credits_only := good
	credits_only.window_count = 0
	testing.expect(t, !publish_allowed(credits_only))
	credits_only.credits_present = true
	testing.expect(t, publish_allowed(credits_only))
	two := good
	two.window_count = 2
	testing.expect(t, publish_allowed(two))
	mutants: [9]Publication
	for i in 0 ..< len(mutants) { mutants[i] = good }
	mutants[0].ticket_ok = false
	mutants[1].agree = false
	mutants[2].code = .Malformed
	mutants[3].cleanup_clear = false
	mutants[4].key_ok = false
	mutants[5].freshness = .Invalid
	mutants[6].window_count = 3
	mutants[7].window_count = 0
	mutants[8].code = .Missing
	for m, i in mutants { testing.expectf(t, !publish_allowed(m), "mutant %d published", i) }
}

@(test)
reset_state_classifies_exactly :: proc(t: ^testing.T) {
	testing.expect_value(t, reset_state(false, 0, 100), Reset_State.Absent)
	testing.expect_value(t, reset_state(false, 50, 100), Reset_State.Absent)
	testing.expect_value(t, reset_state(true, 0, 100), Reset_State.Expired)
	testing.expect_value(t, reset_state(true, 99, 100), Reset_State.Expired)
	testing.expect_value(t, reset_state(true, 100, 100), Reset_State.Expired)
	testing.expect_value(t, reset_state(true, 101, 100), Reset_State.Pending)
	testing.expect_value(t, reset_state(true, max(u64), max(u64)), Reset_State.Expired)
	testing.expect_value(t, reset_state(true, max(u64), max(u64) - 1), Reset_State.Pending)
}

@(test)
help_is_fixed_and_reads_nothing :: proc(t: ^testing.T) {
	for args in ([][]string{{"--help"}, {"-h"}}) {
		f := make_fake("canary")
		defer drop(&f)
		testing.expect_value(t, exec(&f, args), 0)
		testing.expect_value(t, string(f.out[:]), HELP)
		testing.expect_value(t, len(f.err), 0)
		testing.expect_value(t, f.reads, 0)
	}
	testing.expect(t, strings.contains(HELP, "printf '%s\\n' '{\"five_hour\":{\"utilization\":0}}' | noko ai quota --route claude --source oauth"))
	testing.expect(t, strings.contains(HELP, "printf '%s\\n' 'Trial credits: 25/100' | noko ai quota --route kiro --source text"))
	for pair in ([]string{"claude oauth", "codex wham", "codex session", "gemini status", "antigravity status", "kiro text", "muse allowance"}) {
		testing.expect(t, strings.contains(HELP, pair))
	}
}

@(test)
usage_and_unsupported_never_read_stdin :: proc(t: ^testing.T) {
	cases := [][]string{{}, {"--route", "claude"}, {"--bogus"}, {"--route", "SECRETCANARY", "--source", "oauth"}}
	for args in cases {
		f := make_fake("SECRETCANARY")
		defer drop(&f)
		testing.expect_value(t, exec(&f, args), 2)
		testing.expect_value(t, string(f.err[:]), "noko ai quota: usage\n")
		testing.expect_value(t, len(f.out), 0)
		testing.expect_value(t, f.reads, 0)
	}
	pairs := [][2]string{{"claude", "wham"}, {"claude", "text"}, {"codex", "oauth"}, {"gemini", "session"}, {"kiro", "oauth"}, {"muse", "status"}, {"antigravity", "allowance"}}
	for pair in pairs {
		f := make_fake("{}")
		defer drop(&f)
		testing.expect_value(t, exec(&f, {"--route", pair[0], "--source", pair[1]}), 2)
		testing.expect_value(t, string(f.err[:]), "noko ai quota: unsupported\n")
		testing.expect_value(t, len(f.out), 0)
		testing.expect_value(t, f.reads, 0)
	}
}

@(test)
claude_exact_output_whole_and_fragmented :: proc(t: ^testing.T) {
	for chunk in ([]int{0, 1, 7}) {
		f := make_fake(CLAUDE_IN)
		defer drop(&f)
		f.chunk = chunk
		testing.expect_value(t, exec(&f, CLAUDE), 0)
		testing.expect_value(t, string(f.out[:]), CLAUDE_OUT)
		testing.expect_value(t, len(f.err), 0)
	}
}

@(test)
short_writes_deliver_the_same_bytes :: proc(t: ^testing.T) {
	f := make_fake(CLAUDE_IN)
	defer drop(&f)
	f.write_max = 1
	testing.expect_value(t, exec(&f, CLAUDE), 0)
	testing.expect_value(t, string(f.out[:]), CLAUDE_OUT)
}

@(test)
failed_sink_reports_io_without_replay :: proc(t: ^testing.T) {
	f := make_fake(CLAUDE_IN)
	defer drop(&f)
	f.fail_write = true
	testing.expect_value(t, exec(&f, CLAUDE), 1)
	testing.expect_value(t, len(f.out), 0)
	h := make_fake("")
	defer drop(&h)
	h.fail_write = true
	testing.expect_value(t, exec(&h, {"--help"}), 1)
}

@(test)
every_provider_succeeds_with_its_own_identity :: proc(t: ^testing.T) {
	Case :: struct { route, source, body, want: string }
	cases := [?]Case{
		{"claude", "oauth", `{"five_hour":{"utilization":0}}`, `"route":"claude","source":"oauth"`},
		{"codex", "wham", `{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_after_seconds":60}},"credits":{"unlimited":true,"balance":"12.5"}}`, `"used_percent":25000000`},
		{"codex", "session", `{"observed_ms":1000,"primary":{"used_percent":100,"window_minutes":300,"resets_in_seconds":60}}`, `"freshness":"stale"`},
		{"gemini", "status", `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}`, `"route":"gemini"`},
		{"antigravity", "status", `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}`, `"route":"antigravity"`},
		{"muse", "allowance", `{"allowance":{"observedAtMs":1000,"five_hour":{"used_percent":0}}}`, `"route":"muse","source":"allowance"`},
		{"kiro", "text", "Trial credits: 25/100", `"used_percent":25000000`},
	}
	for c in cases {
		f := make_fake(c.body)
		defer drop(&f)
		testing.expectf(t, exec(&f, {"--route", c.route, "--source", c.source}) == 0, "%s %s failed: %s", c.route, c.source, string(f.err[:]))
		out := string(f.out[:])
		testing.expectf(t, strings.contains(out, c.want), "%s %s lacks %s in %s", c.route, c.source, c.want, out)
		testing.expect(t, strings.has_suffix(out, "}\n") && strings.count(out, "\n") == 1)
		testing.expect_value(t, len(f.err), 0)
	}
}

@(test)
session_reset_is_expired_against_independent_receipt :: proc(t: ^testing.T) {
	f := make_fake(`{"observed_ms":1000,"primary":{"used_percent":100,"window_minutes":300,"resets_in_seconds":60}}`)
	defer drop(&f)
	testing.expect_value(t, exec(&f, {"--route", "codex", "--source", "session"}), 0)
	out := string(f.out[:])
	testing.expect(t, strings.contains(out, `"duration_seconds":18000`))
	testing.expect(t, strings.contains(out, `"reset_ms":61000,"expired":true`))
	testing.expect(t, strings.contains(out, `"earliest_reset_ms":61000`))
}

@(test)
rejected_input_prints_only_the_code :: proc(t: ^testing.T) {
	Case :: struct { args: []string, body, code: string }
	bad := [?]Case{
		{CLAUDE, `{"five_hour":{"utilization":0},"seven_day":{"utilization":SECRETCANARY}}`, "malformed"},
		{CLAUDE, `{"five_hour":{"utilization":0}} trailing`, "malformed"},
		{CLAUDE, "\xff\xfe", "malformed"},
		{{"--route", "kiro", "--source", "text"}, "Trial credits: SECRETCANARY", "malformed"},
		{{"--route", "gemini", "--source", "status"}, `{"product":"other","quota":{"a":{"remaining_fraction":0.5}}}`, "malformed"},
		{{"--route", "codex", "--source", "session"}, `{"primary":{"used_percent":1,"window_minutes":300,"resets_in_seconds":60}}`, "malformed"},
	}
	for c in bad {
		f := make_fake(c.body)
		defer drop(&f)
		testing.expect_value(t, exec(&f, c.args), 1)
		testing.expect_value(t, string(f.err[:]), strings.concatenate({"noko ai quota: ", c.code, "\n"}, context.temp_allocator))
		testing.expect_value(t, len(f.out), 0)
	}
	empty := make_fake("")
	defer drop(&empty)
	testing.expect_value(t, exec(&empty, CLAUDE), 1)
	testing.expect_value(t, len(empty.out), 0)
	testing.expect(t, !strings.contains(string(empty.err[:]), "SECRETCANARY"))
}

@(test)
input_bound_is_65536_bytes :: proc(t: ^testing.T) {
	big := make([]u8, MAX_INPUT + 2)
	defer delete(big)
	for i in 0 ..< len(big) { big[i] = ' ' }
	for n in ([]int{MAX_INPUT, MAX_INPUT + 1, MAX_INPUT + 2}) {
		f := Fake{input = big[:n], tail = .Eof, utc = UTC}
		defer drop(&f)
		testing.expect_value(t, exec(&f, CLAUDE), 1)
		want := "noko ai quota: oversize\n" if n > MAX_INPUT else "noko ai quota: malformed\n"
		testing.expect_value(t, string(f.err[:]), want)
		testing.expect_value(t, len(f.out), 0)
		testing.expect(t, f.pos <= MAX_INPUT + 1)
	}
}

@(test)
stalled_failed_and_closed_input_fail_closed :: proc(t: ^testing.T) {
	timeout := make_fake(CLAUDE_IN[:10])
	defer drop(&timeout)
	timeout.tail = .Timeout
	testing.expect_value(t, exec(&timeout, CLAUDE), 1)
	testing.expect_value(t, string(timeout.err[:]), "noko ai quota: timeout\n")
	testing.expect_value(t, len(timeout.out), 0)

	failed := make_fake(CLAUDE_IN[:10])
	defer drop(&failed)
	failed.tail = .Failed
	testing.expect_value(t, exec(&failed, CLAUDE), 1)
	testing.expect_value(t, string(failed.err[:]), "noko ai quota: io\n")
	testing.expect_value(t, len(failed.out), 0)

	// A source that never delivers is bounded by the advancing clock.
	stalled := make_fake("")
	defer drop(&stalled)
	stalled.tail = .Ok
	stalled.step = 1000
	testing.expect_value(t, exec(&stalled, CLAUDE), 1)
	testing.expect_value(t, string(stalled.err[:]), "noko ai quota: timeout\n")
	testing.expect(t, stalled.reads <= 12)
}

@(test)
clock_failure_and_allocation_failure_are_distinct :: proc(t: ^testing.T) {
	clock := make_fake(CLAUDE_IN)
	defer drop(&clock)
	clock.bad_clock = true
	testing.expect_value(t, exec(&clock, CLAUDE), 1)
	testing.expect_value(t, string(clock.err[:]), "noko ai quota: clock_error\n")
	testing.expect_value(t, clock.reads, 0)

	pre_epoch := make_fake(CLAUDE_IN)
	defer drop(&pre_epoch)
	pre_epoch.utc = 0
	testing.expect_value(t, exec(&pre_epoch, CLAUDE), 1)
	testing.expect_value(t, pre_epoch.reads, 0)

	oom := make_fake(CLAUDE_IN)
	defer drop(&oom)
	testing.expect_value(t, exec(&oom, CLAUDE, mem.nil_allocator()), 1)
	testing.expect_value(t, string(oom.err[:]), "noko ai quota: out_of_memory\n")
	testing.expect_value(t, len(oom.out), 0)
	testing.expect_value(t, oom.reads, 0)
}

@(test)
stale_sample_stays_visible_and_age_is_judged_by_reader :: proc(t: ^testing.T) {
	// Observation 1000 against receipt 1000000 is 999000 ms old, above 300000.
	f := make_fake(`{"allowance":{"observedAtMs":1000,"five_hour":{"used_percent":0}}}`)
	defer drop(&f)
	testing.expect_value(t, exec(&f, {"--route", "muse", "--source", "allowance"}), 0)
	out := string(f.out[:])
	testing.expect(t, strings.contains(out, `"freshness":"stale"`) && strings.contains(out, `"observed_ms":1000,`))
	// Exactly at the age limit stays fresh, one millisecond beyond is stale.
	at_limit := make_fake(`{"allowance":{"observedAtMs":700000,"five_hour":{"used_percent":0}}}`)
	defer drop(&at_limit)
	testing.expect_value(t, exec(&at_limit, {"--route", "muse", "--source", "allowance"}), 0)
	testing.expect(t, strings.contains(string(at_limit.out[:]), `"freshness":"fresh"`))
	beyond := make_fake(`{"allowance":{"observedAtMs":699999,"five_hour":{"used_percent":0}}}`)
	defer drop(&beyond)
	testing.expect_value(t, exec(&beyond, {"--route", "muse", "--source", "allowance"}), 0)
	testing.expect(t, strings.contains(string(beyond.out[:]), `"freshness":"stale"`))
}

@(test)
future_observation_is_rejected :: proc(t: ^testing.T) {
	f := make_fake(`{"allowance":{"observedAtMs":1000001,"five_hour":{"used_percent":0}}}`)
	defer drop(&f)
	testing.expect_value(t, exec(&f, {"--route", "muse", "--source", "allowance"}), 1)
	testing.expect_value(t, len(f.out), 0)
}

@(test)
render_fails_closed_when_the_stage_is_short :: proc(t: ^testing.T) {
	snap := q.Snapshot{key = {route = .Claude, source = .OAuth}, freshness = .Fresh, window_count = 1}
	snap.windows[0] = q.Window{name = .Five_Hour}
	full: [STAGE_BYTES]u8
	out, ok := render(full[:], snap)
	testing.expect(t, ok && strings.has_suffix(string(out), "\n"))
	for n in 0 ..< len(out) {
		short, sok := render(full[:n], snap)
		testing.expect(t, !sok && len(short) == 0)
	}
}

@(test)
code_names_are_lowercase_and_distinct :: proc(t: ^testing.T) {
	seen: map[string]bool
	defer delete(seen)
	for c in q.Code {
		name := code_name(c)
		testing.expect(t, name == strings.to_lower(name, context.temp_allocator))
		if c != .Invalid { testing.expectf(t, !seen[name], "duplicate %s", name) }
		seen[name] = true
	}
	testing.expect_value(t, code_name(.Expired_Grant), "expired_grant")
	testing.expect_value(t, code_name(.Missing), "missing")
	testing.expect_value(t, code_name(.Unavailable), "unavailable")
}
