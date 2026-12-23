package main

// External consumer of the two owners. It uses public names only.

import "core:fmt"
import cg "../../../odin/configgraph"
import lc "../../../odin/localconfig"

main :: proc() {
	gate: cg.Gate
	if !cg.gate_init(&gate, .Update_Appearance, 1) || !cg.gate_reserve(&gate, 1) { panic("gate") }
	if !cg.gate_dispatch(&gate, 1, .Mutation, .Update_Appearance) { panic("dispatch") }
	change, admitted := lc.admit_appearance("dev", "dev", "1", "DARK")
	next, decided := lc.decide_appearance(lc.initial_settings(), "dev", "dev", change)
	if admitted != .None || decided != .None || next.revision != 2 || next.color != .Dark { panic("decision") }
	if !cg.gate_settle(&gate, 1, true) || !cg.gate_reply(&gate, 1) { panic("reply") }
	fmt.println("configuration consumer ok")
}
