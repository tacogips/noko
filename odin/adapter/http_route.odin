package adapter

// The five HTTP provider routes: Cursor API, OpenAI, Anthropic, Gemini and
// OpenRouter through the driver of vendor/miko/httpturn. This file maps one
// admitted plan onto the driver the caller supplies and composes it with
// agent.run_turn through run_step_core. It owns no HTTP client, socket,
// credential or endpoint policy, and it adds no retry, fallback or resubmission.
//
// Authority. The provider, the model and the endpoint base come from the typed
// Http_Grant inside the Authorization, never from the Step. The Step only has to
// agree with the grant byte for byte (plan.odin, http_reason). The driver is the
// host's own, built from sealed options. This entry is the only way to reach an
// HTTP route: run_step and the local entries refuse it as an unsupported route.

import "core:mem"
import agent "../../vendor/miko/agent"

// Runs one authorized HTTP turn. `auth` must come from authorize_http and is
// consumed once, even when admission refuses. `limits` must carry the absolute
// deadline and the clock the driver also uses. The caller still releases the
// grant with free_http_authorization and the result with free_step_outcome, both
// with `a`. A route that is not one of the five is refused as unsupported.
run_http_step :: proc(
	driver: agent.Driver,
	step: Step,
	auth: ^Authorization,
	limits: Limits,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> Step_Outcome {
	// An HTTP turn has no launcher, directory or environment.
	return run_step_core(
		agent.run_turn, driver, step, auth, Launch{}, limits, limits.clock, sink, cancel, a,
		nil, nil, acp = false, protocol = false, cursor = false, http = true,
	)
}
