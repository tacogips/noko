#+build darwin
package main

// The public inspect surface of runhost compiles for an outside caller.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.model_inspect
	_ = runhost.Model_Snapshot{}
	_ = runhost.Inspect_Sink(nil)
	_ = runhost.Model_Choice{}
	_ = runhost.Step_Model{}
	_ = runhost.snapshot_id
	_ = runhost.snapshot_journal_revision
	_ = runhost.snapshot_model_revision
	_ = runhost.snapshot_terminal
	_ = runhost.snapshot_profile_mode
	_ = runhost.snapshot_default
	_ = runhost.snapshot_choice_count
	_ = runhost.snapshot_choice_at
	_ = runhost.snapshot_step_count
	_ = runhost.snapshot_step_at
}
