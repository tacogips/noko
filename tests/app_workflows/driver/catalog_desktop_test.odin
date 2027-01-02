#+test
#+build darwin
package main

import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:time"

import appshell "../../../odin/appshell"
import catalog "../../../odin/catalog"
import fp "../../../odin/flowplan"
import kit "../../app_shell/kit"

@(private = "file")
catalog_wait_graph :: proc(sh: ^appshell.Shell, id: string, expected: Catalog_Graph) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if catalog_has_graph(sh, id, 1, expected) {return true}
		time.sleep(10*time.Millisecond)
	}
	return false
}

@(test)
catalog_desktop_reopens_inputs_and_retires_them_on_selection :: proc(t: ^testing.T) {
	tmp := posix.getenv("TMPDIR")
	parent: [posix.PATH_MAX+1]u8
	if !testing.expect(t, tmp != nil && posix.realpath(tmp, raw_data(parent[:])) != nil, "private TMPDIR required") {return}
	name := string(cstring(raw_data(parent[:])))
	suffix :: "/catalog-inputs-XXXXXX"
	if !testing.expect(t, len(name)+len(suffix) < len(parent)) {return}
	copy(parent[len(name):], suffix)
	parent[len(name)+len(suffix)] = 0
	scratch := posix.mkdtemp(raw_data(parent[:]))
	if !testing.expect(t, scratch != nil, "cannot create private fixture") {return}
	home := string(scratch)
	defer testing.expect(t, os.remove_all(home) == nil)

	bindings := [1]fp.Binding{{"p", "one=two"}}
	dependencies := [1]string{"offline"}
	items := [?]catalog.Change_Item{
		{id = "bound", bytes = transmute([]u8)string(BOUND_SOURCE), inputs = {bindings[:], dependencies[:]}},
		{id = "from-file", bytes = transmute([]u8)string(LOCAL_SOURCE)},
	}
	_, seeded := catalog_seed_items(home, items[:], initialize = true)
	if !testing.expect(t, seeded, "catalog fixture was refused") {return}

	prompts := INPUT_PROMPTS
	fixture := Catalog_Fixture{prompts = prompts[:]}
	code := catalog_offscreen_session(home, &fixture, proc(session: ^kit.Session, user: rawptr) -> int {
		f := (^Catalog_Fixture)(user)
		sh, made := catalog_offscreen_shell(session, f)
		if !made {return fail("catalog shell unavailable")}
		defer appshell.shell_destroy(sh)
		if !catalog_wait_row(sh, "bound", 1) || !catalog_wait_row(sh, "from-file", 1) ||
		   !catalog_click_label(sh, "Catalog actions") || !catalog_input_journey(sh, f) {return 1}
		if !catalog_click_label(sh, "from-file") || !catalog_wait_graph(sh, "from-file", .Plain) ||
		   !catalog_click_label(sh, "bound") || !catalog_wait_graph(sh, "bound", .Needs_Inputs) {
			return fail("the exact inputs survived moving to another Catalog row")
		}
		return 0
	})
	testing.expect_value(t, code, 0)
	testing.expect(t, !fixture.bad)
	testing.expect_value(t, fixture.next, len(prompts))
}
