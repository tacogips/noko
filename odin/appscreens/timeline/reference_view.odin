#+build darwin
package timeline_screen

import appmodel "../../appmodel"
import appshell "../../appshell"

@(private)
step_key :: proc(data: ^Data, attempt: u64) -> (u64, bool) {
	if data.instance.session != 0 {return attempt, attempt != 0 && attempt <= ATTEMPT_MASK}
	return show_key(data.run, attempt)
}

@(private)
view_instance_current :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	runtime := appmodel.hub_env(v.shell.model.hub).desktop
	return instance_stamp_current(runtime, s.stamp, s.instance)
}

@(private)
selection_current :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) -> bool {
	if data.run != s.run || data.instance != s.instance {return false}
	if s.instance.session == 0 {return true}
	return data.stamp == s.stamp && s.instance_open_ticket != 0 && data.output_ticket >= s.instance_open_ticket &&
	       view_instance_current(s, v) && appshell.view_problem(v) == ""
}

@(private)
select_number :: proc(s: ^Screen_State, number: u64) {
	s.run, s.attempt = number, 0
	s.output_selected = false
	s.steps, s.events, s.output = {}, {}, {}
}

// Keep an outstanding ticket in Follow until its own outcome arrives. The
// generation makes that acknowledgement unusable for a replacement reference.
@(private)
reset_follow :: proc(s: ^Screen_State) {
	if s.generation < max(u64) {s.generation += 1}
	s.follow.known, s.follow.held = false, false
	s.instance_open_ticket = 0
	s.output_request, s.output_ticket = 0, 0
}

@(private)
open_typed :: proc(s: ^Screen_State, v: ^appshell.View, ref: appmodel.Run_Reference, stamp: appmodel.Desktop_Stamp) -> bool {
	if !appmodel.run_reference_valid(ref) {return false}
	runtime := appmodel.hub_env(v.shell.model.hub).desktop
	if stamp != {} && stamp != appmodel.desktop_observe(runtime) {return false}
	switch target in ref {
	case appmodel.Default_Run:
		changed := select_run(s, target.number)
		if changed {appshell.view_invalidate(v)}
		follow_selection(s, v)
		return changed
	case appmodel.Instance_Run:
		if !instance_stamp_current(runtime, stamp, target) || s.generation >= max(u64) - 1 {return false}
		appshell.view_invalidate(v)
		reset_follow(s)
		s.instance, s.stamp, s.focus = target, stamp, .Rows
		select_number(s, target.session)
		follow_selection(s, v)
		return true
	}
	return false
}
