#+build darwin
package cli

// Native signals, clock and agent driver for one selected step. The driver is
// the same bridge to the Miko adapter that whole plan runs use. The caller arms
// once and keeps the signals armed until its receipt is committed.

import "core:mem"
import local "../../flowplan/local"
import fr "../../flowrun"
import fp "../../flowplan"

step_arm :: proc() -> bool {
	ignore_sigpipe()
	return fr.darwin_arm(nil)
}

step_disarm :: proc() {fr.darwin_disarm(nil)}

step_now_ms :: proc() -> u64 {return fr.darwin_now_ms(nil)}

step_cancelled :: proc() -> bool {return fr.darwin_cancelled(nil)}

execute_selected :: proc(plan: ^fp.Plan, ordinal: fp.Step_Index, incoming: string, caps: fp.Capabilities, cfg: fr.Run_Config, a: mem.Allocator, variant: fp.Prompt_Variant = {}, conversation: ^fr.Call_Agent_Conversation = nil) -> (fr.Run_Result, fp.Diagnostic) {
	dctx := Darwin_Ctx{a = a, conversation = conversation}
	driver := make_driver(&dctx, cfg.grant)
	driver.variant = variant
	observations: local.Observations
	return local.execute_step(plan, ordinal, incoming, caps, cfg, driver, &observations, a)
}
