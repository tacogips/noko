package httpturns

// Trusted host composition of one HTTP provider turn (docs/migration/noko-http-turns.md).
//
// One call to `run` serves one explicit operator grant: one prompt, one POST,
// one bound destination. The admission verdict is pure and comes first. A denied
// turn reaches no allocation, credential use, dial or driver call. The grant is
// copied into the adapter's sealed Authorization, the Miko driver is built from
// options that only this package can make, and nothing here retries, follows a
// redirect, substitutes a provider or launches a process.
//
// Ownership. The caller owns the allocator, the borrowed strings in Run_Input
// and the returned outcome, which it releases with adapter.free_step_outcome and
// the same allocator. `run` allocates only the copies of the sealed grant and
// frees them before it returns.

import "core:mem"
import "../adapter"
import agent "../../vendor/miko/agent"
import httpturn "../../vendor/miko/httpturn"

// The independent host side of the binding. Never derived from the request.
Grant_Input :: struct {
	provider, model, endpoint: string,
}

Run_Input :: struct {
	route:      adapter.Route,
	identity:   adapter.Step_Identity,
	// Request side, from the authored command.
	provider:   string,
	model:      string,
	endpoint:   string,
	grant:      Grant_Input,
	mode:       Mode,
	prompt:     string,
	credential: string, // borrowed bytes of the one credential, public mode only
	revoke:     Revoke,
	// Must carry the clock and the absolute deadline on that clock.
	limits:     adapter.Limits,
}

// Bounded, payload-free facts of one turn for status reporting.
Facts :: struct {
	status:         u16,
	latch:          Latch,
	counts:         Counts,
	possible_write: bool,
	client_error:   int,
	client_phase:   int,
	// Plain copy of the actual Miko facts taken before the caller can release the
	// outcome. Codes and flags only. Zero when the adapter saw no Miko result.
	miko:           adapter.Miko_Facts,
}

@(private)
denied :: proc(v: Verdict) -> adapter.Step_Outcome {
	r := verdict_reason(v)
	return adapter.Step_Outcome{reason = r, category = adapter.reason_category(r)}
}

// Runs one turn. `sink` may be empty. The returned outcome is already settled by
// settle_http, so the adapter's own classification and exit mapping apply.
run :: proc(in_: Run_Input, sink: agent.Event_Sink, cancel: agent.Cancel, a: mem.Allocator) -> (out: adapter.Step_Outcome, facts: Facts) {
	verdict := check_binding(
		in_.route, in_.provider, in_.grant.provider, in_.model, in_.grant.model, in_.endpoint, in_.grant.endpoint, in_.mode,
	)
	if verdict != .Ok {
		return denied(verdict), {}
	}
	resolved, limits_ok := adapter.resolve_limits(in_.limits)
	if !limits_ok || in_.limits.clock.now_ms == nil || in_.limits.absolute_deadline_ms == 0 {
		return adapter.Step_Outcome{reason = .Invalid_Limits, category = .Invalid_Input}, {}
	}
	vendor, vendor_ok := adapter.http_vendor(in_.route)
	if !vendor_ok {
		return denied(.Unknown_Provider), {}
	}
	auth, auth_ok := adapter.authorize_http(in_.identity, in_.route, in_.grant.provider, in_.grant.model, in_.grant.endpoint, a)
	if !auth_ok {
		return adapter.Step_Outcome{reason = .Out_Of_Memory, category = .Internal}, {}
	}
	defer adapter.free_http_authorization(&auth, a)

	ex := Exchange {
		mode         = in_.mode,
		route        = in_.route,
		model        = in_.model,
		base         = auth.http.base,
		authority    = authority_of(auth.http.base),
		credential   = in_.credential,
		revoke       = in_.revoke,
		clock        = in_.limits.clock,
		alloc        = a,
		response_cap = min(resolved.max_stream_bytes, u64(httpturn.RESPONSE_LIMIT)),
	}
	if in_.mode == .Loopback {
		ex.credential = LOOPBACK_TOKEN
	}
	opts := httpturn.Options {
		vendor = vendor,
		operation = .Turn,
		grant = httpturn.Grant {
			vendor = vendor,
			provider = auth.http.provider,
			base = auth.http.base,
			class = httpturn.classify_base(auth.http.base),
			ctx = &ex,
			revoked = revoked_proc,
		},
		transport = httpturn.Transport{ctx = &ex, send = send_proc},
		clock = httpturn.Clock{ctx = in_.limits.clock.ctx, now_ms = in_.limits.clock.now_ms},
		deadline_ms = in_.limits.absolute_deadline_ms,
		limits = httpturn.Limits {
			response_bytes = min(resolved.max_stream_bytes, u64(httpturn.RESPONSE_LIMIT)),
			events = min(u64(resolved.max_events), u64(httpturn.EVENT_LIMIT)),
			output_bytes = min(resolved.max_result_bytes, u64(httpturn.OUTPUT_LIMIT)),
		},
	}
	step := adapter.Step {
		identity   = in_.identity,
		route      = in_.route,
		permission = .Deny_All,
		model      = in_.model,
		prompt     = in_.prompt,
		tools      = .NoTools,
	}
	out = adapter.run_http_step(httpturn.driver(&opts), step, &auth, in_.limits, sink, cancel, a)
	// The sealed grant is spent. Any later poll through it reads as revoked.
	ex.done = true
	settle_http(&out, ex.latch)
	wipe_secrets(&ex)
	facts = Facts {
		status         = ex.status,
		latch          = ex.latch,
		counts         = ex.counts,
		possible_write = ex.possible_write,
		client_error   = int(ex.client_err),
		client_phase   = int(ex.client_phase),
		miko           = out.miko,
	}
	return out, facts
}
