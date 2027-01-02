package workplan

import wb "../workboard"

// Compile-time seeded decision faults for the negative controls in
// tests/workoperator/check.py. Production leaves this empty and none of the
// guarded branches exist then. "stale_accept" skips the expected-version
// comparison; "wrong_command" turns a retitle into a move; "swap_dependency"
// removes the prerequisite an edit asked to add.
MUTANT :: #config(WORKPLAN_MUTANT, "")

@(private)
is_stale :: proc "contextless" (facts: Facts, cap: Capability) -> bool {
	when MUTANT == "stale_accept" {
		return false
	} else {
		return facts.version != cap.expected
	}
}

@(private)
retitle_command :: proc "contextless" (r: Retitle_Req) -> wb.Command {
	when MUTANT == "wrong_command" {
		return wb.Move{id = r.task}
	} else {
		return wb.Retitle{id = r.task, title = r.title}
	}
}

@(private)
depend_command :: proc "contextless" (r: Depend_Req) -> wb.Command {
	when MUTANT == "swap_dependency" {
		return wb.Remove_Dependency{topic = r.topic, task = r.task, required = r.required}
	} else {
		return wb.Add_Dependency{topic = r.topic, task = r.task, required = r.required}
	}
}
