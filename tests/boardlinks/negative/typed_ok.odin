// The typed companion of the negative cases. It must compile.
package main

import wb "../../../odin/workboard"
import wp "../../../odin/workplan"

main :: proc() {
	topic, _ := wb.topic_make("topic:a")
	task := wb.Task_ID(1)
	link := wp.External_Link_Req{topic = topic, task = task, kind = .Drone, target = "t"}
	selection := wp.Select_Req{topic = topic, parent = task}
	state := wb.state_init()
	defer wb.state_release(&state)
	_ = wb.apply(&state, state.version, wb.Add_External{topic, link.task, link.kind, link.target})
	_ = selection
}
