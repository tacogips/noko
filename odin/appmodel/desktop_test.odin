#+test
package appmodel

import "core:testing"
import "core:mem"
import appservice "../appservice"

@(test)
desktop_stamped_input_moves_once :: proc(t: ^testing.T) {
	stamp := Desktop_Stamp{root = {1, 2}, owner = {0 = 1}, profile = {0 = 'a'}, profile_n = 1, selection_generation = 1}
	runtime := Desktop_Runtime{owner = &stamp, observe = proc(p: rawptr) -> Desktop_Stamp {return (^Desktop_Stamp)(p)^}}
	source := Source{
		id = "test",
		open = proc(e: Env, a: mem.Allocator) -> (rawptr, bool) {return nil, true},
		read = proc(p: rawptr, full: bool, stop: ^appservice.Signal, d: ^Draft, problem: ^Problem) -> Read_Status {return .Unchanged},
		close = proc(p: rawptr) {},
		desktop_act = proc(p: rawptr, a: Action, stop: ^appservice.Signal) -> Desktop_Outcome {return {state = .Pending}},
		visible_ms = MIN_PERIOD_MS,
		hidden_ms = MIN_PERIOD_MS,
	}
	h, ok := hub_create({desktop = &runtime}, {source}, context.allocator)
	if !testing.expect(t, ok) {return}
	defer hub_destroy(h)
	key := Desktop_Key{stamp = stamp, section_generation = 1, verb = 1, target = 1}
	ticket, posted := hub_post_desktop(h, 0, key, input = {7, 9})
	if !testing.expect(t, posted) {return}
	action, started := hub_begin_action(h)
	if !testing.expect(t, started && action.ticket == ticket) {return}
	other := action
	other.desktop.section_generation += 1
	testing.expect(t, hub_take_desktop(h, other) == nil)
	d := hub_take_desktop(h, action)
	defer hub_release_desktop(h, d)
	testing.expect(t, len(d) == 2 && d[0] == 7 && d[1] == 9)
	testing.expect(t, hub_take_desktop(h, action) == nil)
	hub_finish_action(h, action, 0, {state = .Pending})
	model := Model{hub = h}
	out, received := model_outcome(&model)
	testing.expect(t, received && out.ticket == ticket && out.desktop.key == key && out.desktop.state == .Pending)
	stamp.selection_generation += 1
	_, stale := hub_post_desktop(h, 0, key)
	testing.expect(t, !stale)
}

@(test)
desktop_reference_separates_equal_session_numbers :: proc(t: ^testing.T) {
	id, _ := desktop_text("nightly")
	profile, _ := desktop_text("default")
	digest := Desktop_Digests{revision = {0 = 1}, instance = {0 = 2}}
	default_ref := Run_Reference(Default_Run{7})
	instance_ref := Run_Reference(Instance_Run{{root = {1, 2}, profile = profile, identity = id,
		revision = 3, selection_revision = 2, selected = true, birth = digest, digests = digest}, 7})
	testing.expect(t, run_reference_valid(default_ref) && run_reference_valid(instance_ref))
	testing.expect(t, default_ref != instance_ref && !run_reference_valid({}))
}
