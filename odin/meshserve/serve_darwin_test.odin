#+test
#+build darwin
package meshserve

// The launcher boundary, driven through the production router. No socket, agent
// or network is involved.

import "core:testing"

@(test)
launch_runs_only_behind_the_injected_launcher :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	body := `{"task_id":"t-1","topic":"topic:a","payload":"go"}`
	offline := Server{root = f.root, config = &f.config}
	refused := respond(&offline, "POST", "/sub/launch", transmute([]u8)body)
	testing.expect_value(t, refused.status, 503)
	testing.expect_value(t, refused.body, `{"error":"local drone launcher unavailable"}`)

	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	wired := fake_server(&f, &fake, 4)
	started := respond(&wired, "POST", "/sub/launch", transmute([]u8)body)
	testing.expect_value(t, started.status, 200)
	testing.expect_value(t, started.body, `{"task_id":"t-1","status":"launched"}`)
	testing.expect(t, fake.starts == 1 && fake.seen)

	bad := "{}"
	testing.expect_value(t, respond(&wired, "POST", "/sub/launch", transmute([]u8)bad).status, 400)
	testing.expect_value(t, fake.starts, 1)
	fake.accept = false
	second := `{"task_id":"t-2","topic":"topic:a","payload":"go"}`
	failed := respond(&wired, "POST", "/sub/launch", transmute([]u8)second)
	testing.expect_value(t, failed.status, 502)
	testing.expect_value(t, failed.body, `{"error":"local drone launch failed"}`)

	dial := respond(&wired, "POST", "/federation/dial", nil)
	testing.expect_value(t, dial.status, 503)
	testing.expect_value(t, dial.body, `{"error":"live Tailscale peer federation is unavailable"}`)
	testing.expect_value(t, respond(&wired, "GET", "/nope", nil).status, 404)
	free_all(context.temp_allocator)
}
