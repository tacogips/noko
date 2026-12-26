package main

// Positive external usage probe. It uses only the exported surface of
// odin/providertransport the way a later host would: open, borrow the dialer,
// inspect and release. It starts no resolver, connection or TLS and never
// calls the dialer. It exits 0 when every expectation holds.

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

	_, none_status := pt.open(.None, "", ctl)
	expect(none_status == .Unknown_Destination, "destination none is refused")
	_, bad_model := pt.open(.Gemini, "bad model", ctl)
	expect(bad_model == .Invalid_Model, "gemini model is validated")
	_, no_probe := pt.open(.OpenAi, "", pt.Control{end_ms = 61_000})
	expect(no_probe == .Invalid_Control, "missing probes are refused")
	late := ctl
	late.end_ms = 1_000
	_, expired := pt.open(.OpenAi, "", late)
	expect(expired == .Time, "an expired end is refused")

	dests := [?]pt.Destination{.OpenAi, .Anthropic, .Gemini, .OpenRouter, .Cursor_Api}
	for d in dests {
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

	var_http: http.Dialer
	expect(var_http.dial == nil, "http dialer type is the pinned client's")
	if failed { os.exit(1) }
	fmt.println("public probe: ok")
}
