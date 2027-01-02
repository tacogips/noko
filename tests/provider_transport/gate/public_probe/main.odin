package main

// Positive external usage probe. It uses only the exported surface of
// odin/providertransport the way a later host would: open, borrow the dialer,
// inspect and release. It also exercises the dialer's denial path without a
// reservation. It starts no resolver, connection or TLS.

import "core:fmt"
import "core:os"
import http "../../../../vendor/odin-http-client/odin/http"
import pt "../../../../odin/providertransport"

Probe_Clock :: struct {
	now:       i64,
	cancelled: bool,
	revoked:   bool,
}

probe_cancelled :: proc(ctx: rawptr) -> bool { return (^Probe_Clock)(ctx).cancelled }
probe_revoked :: proc(ctx: rawptr) -> bool { return (^Probe_Clock)(ctx).revoked }
probe_now :: proc(ctx: rawptr) -> i64 { return (^Probe_Clock)(ctx).now }

failed := false

expect :: proc(ok: bool, what: string) {
	if !ok {
		failed = true
		fmt.eprintln("public probe: failed:", what)
	}
}

main :: proc() {
	expect(pt.ADAPTER_READY, "ADAPTER_READY is set where native support exists")

	clk := Probe_Clock{now = 1_000}
	ctl := pt.Control{ctx = &clk, cancelled = probe_cancelled, revoked = probe_revoked, now_ms = probe_now, end_ms = 61_000}

	for d in ([?]pt.Destination{.None, pt.Destination(9), pt.Destination(255)}) {
		h, status := pt.open(d, "", ctl)
		expect(status == .Unknown_Destination && h == nil, "unknown destination is refused")
		pt.release(&h)
	}
	_, bad_model := pt.open(.Gemini, "bad model", ctl)
	expect(bad_model == .Invalid_Model, "gemini model is validated")
	_, no_probe := pt.open(.OpenAi, "", pt.Control{end_ms = 61_000})
	expect(no_probe == .Invalid_Control, "missing probes are refused")
	late := ctl
	late.end_ms = 1_000
	_, expired := pt.open(.OpenAi, "", late)
	expect(expired == .Time, "an expired end is refused")

	dests := [?]pt.Destination{
		.OpenAi, .Anthropic, .Gemini, .OpenRouter, .Cursor_Api,
		.OpenRouter_Decisions, .OpenRouter_Extractions, .TypeSafe_SystemOne,
	}
	for d, i in dests {
		expect(int(d) == i + 1, "destination wire ordinal")
		model := d == .Gemini ? "synthetic-segment" : ""
		h, status := pt.open(d, model, ctl)
		expect(status == .Ok && h != nil, "open succeeds for every row")
		if status != .Ok { continue }
		dialer := pt.dialer(h)
		expect(dialer.user != nil && dialer.dial != nil, "dialer is borrowed from the handle")
		r, ok := pt.inspect(h)
		expect(ok, "inspect answers")
		expect(r.dest == d, "inspect keeps the destination")
		expect(r.stage == .Bound || r.stage == .Fresh, "a new session has not dialed")
		expect(r.dials == 0 && r.connects == 0 && r.resolver_starts == 0 && r.writes == 0, "no effect before dial")
		expect(!r.possible_write && !r.pin_set && r.fault == .None, "a new session is clean")
		h2 := h
		pt.release(&h2)
		expect(h2 == nil, "release clears the handle")
		pt.release(&h2)
		expect(h2 == nil, "a second release is a no-op")
	}

	check_target_matrix(ctl)

	var_http: http.Dialer
	expect(var_http.dial == nil, "http dialer type is the pinned client's")
	if failed { os.exit(1) }
	fmt.println("public probe: ok")
}

check_target_matrix :: proc(ctl: pt.Control) {
	Row :: struct {
		dest: pt.Destination,
		uri:  string,
	}
	rows := [?]Row{
		{.OpenAi, "https://api.openai.com/v1/responses"},
		{.Anthropic, "https://api.anthropic.com/v1/messages"},
		{.Gemini, "https://generativelanguage.googleapis.com/v1beta/models/synthetic-segment:streamGenerateContent?alt=sse"},
		{.OpenRouter, "https://openrouter.ai/api/v1/chat/completions"},
		{.Cursor_Api, "https://api.cursor.com/v0/agents"},
		{.OpenRouter_Decisions, "https://openrouter.ai/api/alpha/decisions"},
		{.OpenRouter_Extractions, "https://openrouter.ai/api/alpha/extractions"},
		{.TypeSafe_SystemOne, "https://api.typesafe.ai/v1/systemone"},
	}
	model :: "synthetic-segment"
	for row in rows {
		for other in rows {
			target, parsed := http.parse_uri(other.uri, false)
			expect(parsed == .None, other.uri)
			if parsed != .None { continue }
			matched := row.dest == other.dest
			typed := row.dest == .OpenRouter_Decisions || row.dest == .OpenRouter_Extractions || row.dest == .TypeSafe_SystemOne
			expect(pt.typed_uri_allowed(row.dest, other.uri) == (typed && matched), other.uri)
			expect((pt.target_check(row.dest, &target, model) == .None) == matched, other.uri)
			if !matched { check_dial_denied(ctl, row.dest, &target, model) }
		}
	}

	for uri in ([?]string{
		"",
		"https://",
		"https://openrouter.ai",
		"http://openrouter.ai/api/alpha/decisions",
		"HTTPS://openrouter.ai/api/alpha/decisions",
		"https://OpenRouter.ai/api/alpha/decisions",
		"https://openrouter.ai./api/alpha/decisions",
		"https://openrouter.ai.example/api/alpha/decisions",
		"https://openrouter.ai:443/api/alpha/decisions",
		"https://openrouter.ai:8443/api/alpha/decisions",
		"https://u@openrouter.ai/api/alpha/decisions",
		"https://127.0.0.1/api/alpha/decisions",
		"https://openrouter.ai/api/alpha/decisions/",
		"https://openrouter.ai/api/alpha/./decisions",
		"https://openrouter.ai/api/alpha/%64ecisions",
		"https://openrouter.ai/api/alpha/decisions?x=1",
		"https://openrouter.ai/api/alpha/decisions#x",
		"https://openrouter.ai/api/alpha/decisions\x00",
	}) {
		expect(!pt.typed_uri_allowed(.OpenRouter_Decisions, uri), uri)
		target, parsed := http.parse_uri(uri, false)
		if parsed == .None { check_dial_denied(ctl, .OpenRouter_Decisions, &target, model) }
	}
	check_dial_denied(ctl, .OpenRouter_Decisions, nil, model)
}

check_dial_denied :: proc(ctl: pt.Control, dest: pt.Destination, target: ^http.Target, model: string) {
	h, status := pt.open(dest, model, ctl)
	expect(status == .Ok && h != nil, "open for rejection test")
	if status != .Ok || h == nil { return }
	d := pt.dialer(h)
	_, err, phase := d.dial(d.user, target, http.default_limits())
	expect(err == .Policy_Denied && phase == .Dial, "wrong target denied at dial")
	r, seen := pt.inspect(h)
	expect(seen && r.stage == .Terminal && r.fault == .Policy && r.dials == 1, "denial spends dial")
	expect(r.resolver_starts == 0 && r.connects == 0 && r.writes == 0 && !r.possible_write, "no effects on denied target")
	pt.release(&h)
	expect(h == nil, "release clears denied session")
}
