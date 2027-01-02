package quotacli

// `noko ai quota`: offline, read-only inspection of one caller-selected
// provider quota response on stdin. The reviewed agentquota Reader decodes
// and judges freshness. This package only selects, bounds input, decides
// publication and formats. No path, environment, process or network is used.

import "base:intrinsics"
import q "../agentquota"

// Empty in production. Verification builds name one seeded defect.
MUTANT :: #config(QUOTACLI_MUTANT, "")

MAX_INPUT :: 65536
GRANT_MS :: 30000
BUDGET_MS :: 10000
MAX_AGE_MS :: 300000
OUTPUT_MS :: 1000
STAGE_BYTES :: 4096
WRITE_CHUNK :: 512

Stream :: enum u8 { Out, Err }
Io_Status :: enum u8 { Ok, Eof, Timeout, Failed }

// Host borrows its context for the call only. read and write wait at most
// wait_ms. write reports accepted bytes, which may be short.
Host :: struct {
	ctx:   rawptr,
	clock: q.Clock,
	read:  proc(ctx: rawptr, buf: []u8, wait_ms: u64) -> (n: int, st: Io_Status),
	write: proc(ctx: rawptr, stream: Stream, data: []u8, wait_ms: u64) -> (n: int, st: Io_Status),
}

HELP :: `noko ai quota: inspect one provider quota response offline.

usage:
  noko ai quota --route ROUTE --source SOURCE
  noko ai quota --help | -h

Reads exactly one response from standard input until EOF, at most 65536 bytes.
It never starts a model, a process or a network call, never reads files, the
environment or credentials, and never asks for a login. Input is untrusted.
The result describes that one sample only. It does not authenticate an account,
grant model access or predict future availability.

routes and sources (the caller asserts where the response came from):
  claude oauth        claude usage JSON
  codex wham          codex usage JSON
  codex session       codex session JSON with observed_ms
  gemini status       status JSON for product antigravity
  antigravity status  status JSON for product antigravity
  kiro text           kiro usage text
  muse allowance      muse allowance JSON

output: one compact JSON line on standard output.
  keys: route, source, observed_ms, received_ms, freshness, any_limit_hit,
  earliest_reset_ms, windows, credits
  freshness is fresh or stale. A stale sample stays visible and nothing is
  advanced, so check it. Percentages are millionths of a percentage point,
  credit amounts are millionths of the named unit, times are Unix milliseconds.
  Overage shows as used_percent above 100000000. null means unknown or absent.
  Zero, false and epoch zero are real values. expired is true when reset_ms is
  at or before received_ms and null without a reset.
time: received_ms is the clock of this process, never a timestamp in the data.
  Input must finish within 10000 ms. Age above 300000 ms makes a sample stale.

exit codes:
  0 success or help
  1 failure, with only "noko ai quota: CODE" on standard error
  2 usage error (usage) or incompatible route and source (unsupported)
Scripts must check the exit status.

examples with synthetic data:
  printf '%s\n' '{"five_hour":{"utilization":0}}' | noko ai quota --route claude --source oauth
  printf '%s\n' 'Trial credits: 25/100' | noko ai quota --route kiro --source text
`

Parse_Kind :: enum u8 { Usage, Help, Run }
Parsed :: struct {
	kind:   Parse_Kind,
	route:  q.Route,
	source: q.Source,
}

// parse takes the tail after `ai quota`. It never reads stdin.
parse :: proc(args: []string) -> Parsed {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") { return Parsed{kind = .Help} }
	if len(args) != 4 { return Parsed{} }
	route: q.Route
	source_v: q.Source
	have_route, have_source := false, false
	for i := 0; i < 4; i += 2 {
		switch args[i] {
		case "--route":
			if have_route { return Parsed{} }
			have_route = true
			route = route_of(args[i + 1])
		case "--source":
			if have_source { return Parsed{} }
			have_source = true
			source_v = source_of(args[i + 1])
		case:
			return Parsed{}
		}
	}
	if !have_route || !have_source || route == .Invalid || source_v == .Invalid { return Parsed{} }
	return Parsed{kind = .Run, route = route, source = source_v}
}

route_of :: proc(s: string) -> q.Route {
	switch s {
	case "claude":
		when MUTANT == "route" { return .Codex } else { return .Claude }
	case "codex": return .Codex
	case "gemini": return .Gemini
	case "antigravity": return .Antigravity
	case "muse": return .Muse
	case "kiro": return .Kiro
	}
	return .Invalid
}

source_of :: proc(s: string) -> q.Source {
	switch s {
	case "oauth": return .OAuth
	case "wham": return .Wham
	case "session": return .Session
	case "status": return .Status
	case "allowance": return .Allowance
	case "text": return .Text
	}
	return .Invalid
}

route_name :: proc(r: q.Route) -> string {
	#partial switch r {
	case .Claude: return "claude"
	case .Codex: return "codex"
	case .Gemini: return "gemini"
	case .Antigravity: return "antigravity"
	case .Muse: return "muse"
	case .Kiro: return "kiro"
	}
	return "invalid"
}

source_name :: proc(s: q.Source) -> string {
	#partial switch s {
	case .OAuth: return "oauth"
	case .Wham: return "wham"
	case .Session: return "session"
	case .Status: return "status"
	case .Allowance: return "allowance"
	case .Text: return "text"
	}
	return "invalid"
}

// Lowercase Reader codes, verbatim. Invalid is an inconsistent result.
code_name :: proc(c: q.Code) -> string {
	switch c {
	case .Invalid: return "binding"
	case .Ok: return "ok"
	case .Unsupported: return "unsupported"
	case .Denied: return "denied"
	case .Expired_Grant: return "expired_grant"
	case .Clock_Error: return "clock_error"
	case .Exhausted: return "exhausted"
	case .In_Progress: return "in_progress"
	case .Cancelled: return "cancelled"
	case .Superseded: return "superseded"
	case .Already_Claimed: return "already_claimed"
	case .Busy: return "busy"
	case .Mismatched_Response: return "mismatched_response"
	case .Timeout: return "timeout"
	case .Missing: return "missing"
	case .Missing_Auth: return "missing_auth"
	case .Unauthorized: return "unauthorized"
	case .Rate_Limited: return "rate_limited"
	case .Temporary: return "temporary"
	case .Unavailable: return "unavailable"
	case .Malformed: return "malformed"
	case .Oversize: return "oversize"
	case .Out_Of_Memory: return "out_of_memory"
	case .Cleanup_Failed: return "cleanup_failed"
	}
	return "binding"
}

// ---- Pure publication decision (replayed by the Quint model) ----

Publication :: struct {
	ticket_ok:       bool, // reselected ticket equals the original selection
	agree:           bool, // acquire and read outcomes are identical
	code:            q.Code,
	cleanup_clear:   bool,
	key_ok:          bool, // snapshot key equals the full selected Key
	freshness:       q.Freshness,
	window_count:    u8,
	credits_present: bool,
}

publish_allowed :: proc(p: Publication) -> bool {
	when MUTANT == "publish_on_denial" {
		if !p.ticket_ok && p.agree && p.code == .Ok { return true }
	}
	when MUTANT == "stale_bit" {
		if p.freshness == .Stale { return false }
	}
	return p.ticket_ok && p.agree && p.code == .Ok && p.cleanup_clear && p.key_ok &&
		(p.freshness == .Fresh || p.freshness == .Stale) &&
		p.window_count <= 2 && (p.window_count > 0 || p.credits_present)
}

Reset_State :: enum u8 { Absent, Pending, Expired }

// A known reset expires exactly when it is at or before receipt.
reset_state :: proc(present: bool, reset_ms, received_ms: u64) -> Reset_State {
	if !present { return .Absent }
	when MUTANT == "equality_expiry" {
		return .Expired if reset_ms < received_ms else .Pending
	} else {
		return .Expired if reset_ms <= received_ms else .Pending
	}
}

publication_of :: proc(selected, reselected: q.Ticket, key: q.Key, first, second: q.Outcome) -> Publication {
	cleanup := second.cleanup
	return Publication{
		ticket_ok = selected == reselected,
		agree = first == second,
		code = second.code,
		cleanup_clear = !cleanup.lost && !cleanup.overrun && !cleanup.reap_failed,
		key_ok = second.snapshot.key == key,
		freshness = second.snapshot.freshness,
		window_count = second.snapshot.window_count,
		credits_present = second.snapshot.credits.present,
	}
}

// ---- Rendering into a fixed stage ----

@(private)
Stage :: struct {
	buf: []u8,
	n:   int,
	bad: bool,
}

@(private)
put :: proc(s: ^Stage, text: string) {
	if s.n + len(text) > len(s.buf) { s.bad = true; return }
	copy(s.buf[s.n:], text)
	s.n += len(text)
}

@(private)
put_u64 :: proc(s: ^Stage, v: u64) {
	digits: [20]u8
	i := len(digits)
	x := v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	put(s, string(digits[i:]))
}

@(private)
put_opt :: proc(s: ^Stage, v: q.Optional_U64) {
	if v.present { put_u64(s, v.value) } else { put(s, "null") }
}

@(private)
put_bool :: proc(s: ^Stage, v: bool) { put(s, "true" if v else "false") }

@(private)
put_opt_bool :: proc(s: ^Stage, v: q.Optional_Bool) {
	if v.present { put_bool(s, v.value) } else { put(s, "null") }
}

@(private)
put_expired :: proc(s: ^Stage, reset: q.Optional_U64, received: u64) {
	switch reset_state(reset.present, reset.value, received) {
	case .Absent: put(s, "null")
	case .Pending: put(s, "false")
	case .Expired: put(s, "true")
	}
}

@(private)
put_key :: proc(s: ^Stage, key: string, text: string) {
	put(s, "\"")
	put(s, key)
	put(s, "\":\"")
	put(s, text)
	put(s, "\"")
}

window_name :: proc(n: q.Window_Name) -> string {
	#partial switch n {
	case .Five_Hour: return "five_hour"
	case .Seven_Day: return "seven_day"
	case .Primary: return "primary"
	case .Secondary: return "secondary"
	case .Billing_Cycle: return "billing_cycle"
	}
	return "invalid"
}

// render writes the one-line JSON object. ok is false on overflow.
render :: proc(buf: []u8, snap: q.Snapshot) -> (out: []u8, ok: bool) {
	s := Stage{buf = buf}
	put(&s, "{")
	put_key(&s, "route", route_name(snap.key.route))
	put(&s, ",")
	put_key(&s, "source", source_name(snap.key.source))
	put(&s, ",\"observed_ms\":")
	put_u64(&s, snap.observed_ms)
	put(&s, ",\"received_ms\":")
	put_u64(&s, snap.received_ms)
	put(&s, ",")
	put_key(&s, "freshness", "fresh" if snap.freshness == .Fresh else "stale")
	put(&s, ",\"any_limit_hit\":")
	put_bool(&s, snap.any_limit_hit)
	put(&s, ",\"earliest_reset_ms\":")
	put_opt(&s, snap.earliest_reset_ms)
	put(&s, ",\"windows\":[")
	for i in 0 ..< int(snap.window_count) {
		w := snap.windows[i]
		if i > 0 { put(&s, ",") }
		put(&s, "{")
		put_key(&s, "name", window_name(w.name))
		put(&s, ",\"duration_seconds\":")
		put_opt(&s, w.duration_seconds)
		put(&s, ",\"used_percent\":")
		put_opt(&s, w.used_percent)
		put(&s, ",\"remaining_percent\":")
		put_opt(&s, w.remaining_percent)
		put(&s, ",\"hit\":")
		put_bool(&s, w.hit)
		put(&s, ",\"reset_ms\":")
		put_opt(&s, w.reset_ms)
		put(&s, ",\"expired\":")
		put_expired(&s, w.reset_ms, snap.received_ms)
		put(&s, "}")
	}
	put(&s, "],\"credits\":")
	c := snap.credits
	if c.present {
		put(&s, "{")
		put_key(&s, "unit", "usd" if c.unit == .USD else "provider_credits")
		put(&s, ",\"enabled\":")
		put_opt_bool(&s, c.enabled)
		put(&s, ",\"unlimited\":")
		put_opt_bool(&s, c.unlimited)
		put(&s, ",\"used\":")
		put_opt(&s, c.used)
		put(&s, ",\"limit\":")
		put_opt(&s, c.limit)
		put(&s, ",\"balance\":")
		put_opt(&s, c.balance)
		put(&s, ",\"used_percent\":")
		put_opt(&s, c.used_percent)
		put(&s, ",\"reset_ms\":")
		put_opt(&s, c.reset_ms)
		put(&s, ",\"expired\":")
		put_expired(&s, c.reset_ms, snap.received_ms)
		put(&s, "}")
	} else {
		put(&s, "null")
	}
	put(&s, "}\n")
	if s.bad { return nil, false }
	return s.buf[:s.n], true
}

// ---- Output with one shared budget ----

@(private)
Sink :: struct {
	host:     Host,
	started:  bool,
	deadline: u64,
}

@(private)
sink_write :: proc(k: ^Sink, stream: Stream, data: []u8) -> bool {
	if stream == .Err {
		// Diagnostics are best effort and never depend on the clock, so a
		// clock failure or a spent budget still reports its code. The host
		// enforces the wait and zero progress is bounded by a retry count.
		rest := data
		idle := 0
		for len(rest) > 0 && idle < 3 {
			chunk := rest[:min(len(rest), WRITE_CHUNK)]
			n, st := k.host.write(k.host.ctx, .Err, chunk, OUTPUT_MS)
			if n < 0 || n > len(chunk) { return false }
			rest = rest[n:]
			if n == 0 { idle += 1 }
			if st != .Ok { return len(rest) == 0 }
		}
		return len(rest) == 0
	}
	now, _, ok := k.host.clock.sample(k.host.clock.ctx)
	if !ok { return false }
	if !k.started {
		if now > max(u64) - OUTPUT_MS { return false }
		k.started = true
		k.deadline = now + OUTPUT_MS
	}
	rest := data
	for len(rest) > 0 {
		t, _, tok := k.host.clock.sample(k.host.clock.ctx)
		if !tok || t >= k.deadline { return false }
		chunk := rest[:min(len(rest), WRITE_CHUNK)]
		n, st := k.host.write(k.host.ctx, stream, chunk, k.deadline - t)
		if n < 0 || n > len(chunk) { return false }
		rest = rest[n:]
		if st != .Ok { return len(rest) == 0 }
	}
	return true
}

@(private)
fail :: proc(k: ^Sink, name: string) -> int {
	line: [64]u8
	s := Stage{buf = line[:]}
	put(&s, "noko ai quota: ")
	put(&s, name)
	put(&s, "\n")
	if !s.bad { _ = sink_write(k, .Err, s.buf[:s.n]) }
	return 2 if name == "usage" || name == "unsupported" else 1
}

// sample acquires and validates the same offline sample used by the CLI.
sample :: proc(p: Parsed, host: Host, allocator := context.allocator) -> (q.Snapshot, string) {
	if p.kind != .Run {return {}, "usage"}
	key := q.Key{route = p.route, account = 1, generation = 1, source = p.source, transport = .Response}
	if !q.supported(key) { return {}, "unsupported" }
	if host.clock.sample == nil || host.read == nil { return {}, "io" }

	r: q.Reader
	if !q.init(&r, 1) { return {}, "binding" }
	start, utc, cok := host.clock.sample(host.clock.ctx)
	if !cok || utc == 0 || start > max(u64) - GRANT_MS || start > max(u64) - BUDGET_MS { return {}, "clock_error" }
	request := q.Request{key = key, grant_id = 1, budget_ms = BUDGET_MS, max_age_ms = MAX_AGE_MS}
	grant := q.Grant{key = key, id = 1, expiry_ms = start + GRANT_MS}
	ticket, code := q.begin(&r, request, grant, host.clock)
	if code != .Ok { return {}, code_name(code) }
	defer _ = q.revoke(&r)

	buf, merr := make([]u8, MAX_INPUT + 1, allocator)
	if merr != nil || len(buf) != MAX_INPUT + 1 {
		_ = q.cancel(&r, ticket)
		return {}, "out_of_memory"
	}
	defer {
		intrinsics.mem_zero_volatile(raw_data(buf), len(buf))
		delete(buf, allocator)
	}

	// Read through EOF or byte 65537 within the remaining input budget.
	total := 0
	for total <= MAX_INPUT {
		now, _, ok := host.clock.sample(host.clock.ctx)
		if !ok || now < start { _ = q.cancel(&r, ticket); return {}, "clock_error" }
		spent := now - start
		if spent >= BUDGET_MS { _ = q.cancel(&r, ticket); return {}, "timeout" }
		n, st := host.read(host.ctx, buf[total:], BUDGET_MS - spent)
		if n < 0 || n > len(buf) - total { _ = q.cancel(&r, ticket); return {}, "io" }
		total += n
		if st == .Eof { break }
		if st == .Timeout { _ = q.cancel(&r, ticket); return {}, "timeout" }
		if st == .Failed { _ = q.cancel(&r, ticket); return {}, "io" }
	}

	reply := q.Reply{ticket = ticket, status = .Ok, bytes = buf[:total]}
	first := q.acquire(&r, ticket, q.Input{transport = .Response, reply = reply})
	second := q.read(&r, ticket)
	if first.code != .Ok { return {}, code_name(first.code) }
	if second.code != .Ok && second.code != first.code { return {}, "binding" }
	if !publish_allowed(publication_of(ticket, ticket, key, first, second)) {
		return {}, code_name(second.code) if second.code != .Ok else "binding"
	}
	return second.snapshot, ""
}

// run executes one invocation. args is the tail after `ai quota`.
// Memory: one input buffer from allocator, wiped and freed on every exit.
run :: proc(args: []string, host: Host, allocator := context.allocator) -> int {
	k := Sink{host = host}
	p := parse(args)
	switch p.kind {
	case .Usage:
		return fail(&k, "usage")
	case .Help:
		if !sink_write(&k, .Out, transmute([]u8)string(HELP)) { return fail(&k, "io") }
		return 0
	case .Run:
	}
	if host.write == nil && q.supported(q.Key{route = p.route, account = 1, generation = 1, source = p.source, transport = .Response}) {return fail(&k, "io")}
	snapshot, problem := sample(p, host, allocator)
	if problem != "" {return fail(&k, problem)}
	stage: [STAGE_BYTES]u8
	out, ok := render(stage[:], snapshot)
	if !ok { return fail(&k, "io") }
	if !sink_write(&k, .Out, out) { return fail(&k, "io") }
	return 0
}
