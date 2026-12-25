#+test
#+build darwin
package meshserve

// The launcher boundary, driven through the production router. No socket, agent
// or network is involved.

import store "../meshstore"
import "core:testing"

@(private = "file")
Spy :: struct {
	calls:  int,
	accept: bool,
	seen:   bool,
}

@(private = "file")
spy_launch :: proc(ctx: rawptr, task: Sub_Task) -> bool {
	spy := cast(^Spy)ctx
	spy.calls += 1
	spy.seen = task == Sub_Task{"t-1", "topic:a", "go"}
	return spy.accept
}

@(test)
launch_runs_only_behind_the_injected_launcher :: proc(t: ^testing.T) {
	config := store.Config{env_id = "sub", role = .Sub}
	body := `{"task_id":"t-1","topic":"topic:a","payload":"go"}`
	offline := Server{config = &config}
	refused := respond(&offline, "POST", "/sub/launch", transmute([]u8)body)
	testing.expect_value(t, refused.status, 503)
	testing.expect_value(t, refused.body, `{"error":"local drone launcher unavailable"}`)

	spy := Spy{accept = true}
	wired := Server{config = &config, launcher = spy_launch, launcher_ctx = &spy}
	started := respond(&wired, "POST", "/sub/launch", transmute([]u8)body)
	testing.expect_value(t, started.status, 200)
	testing.expect_value(t, started.body, `{"task_id":"t-1","status":"launched"}`)
	testing.expect(t, spy.calls == 1 && spy.seen)

	bad := "{}"
	testing.expect_value(t, respond(&wired, "POST", "/sub/launch", transmute([]u8)bad).status, 400)
	testing.expect_value(t, spy.calls, 1)
	spy.accept = false
	testing.expect_value(t, respond(&wired, "POST", "/sub/launch", transmute([]u8)body).status, 502)

	dial := respond(&wired, "POST", "/federation/dial", nil)
	testing.expect_value(t, dial.status, 503)
	testing.expect_value(t, dial.body, `{"error":"live Tailscale peer federation is unavailable"}`)
	testing.expect_value(t, respond(&wired, "GET", "/nope", nil).status, 404)
}
