#+build darwin
package workflow_usage_native

// Replays the deterministic witnesses of WorkflowUsage.qnt through the public
// production decisions. The expectations are the literal observations of the
// model runs. Cancellation, drain and defect witnesses are publication
// decisions of the CLI and are exercised by check.py against the real binary.

import "core:testing"
import agent "../../../vendor/miko/agent"
import fr "../../../odin/flowrun"
import fu "../../../odin/flowusage"

Accept :: struct {
	serial:  u32,
	present: bool,
	value:   u64,
}

Witness :: struct {
	name:     string,
	steps:    []Accept,
	attempts: u32,
	known:    bool,
	sum:      u128,
}

@(test)
model_witnesses_replay_production :: proc(t: ^testing.T) {
	witnesses := [?]Witness{
		{"ordered_run", {{1, true, 7}, {2, true, 9}}, 2, true, 16},
		{"reverse_run", {{2, true, 9}, {1, true, 7}}, 2, true, 16},
		{"retry_run", {{1, true, 7}, {2, true, 7}}, 2, true, 14},
		{"duplicate_run", {{1, true, 7}, {1, true, 7}, {1, true, 7}}, 1, true, 7},
		{"missing_run", {{1, false, 0}}, 1, false, 0},
		{"zero_run", {{1, true, 0}}, 1, true, 0},
		{"partial_run", {{1, true, 7}, {2, false, 0}}, 2, false, 0},
		{"maximum_serial_run", {{256, true, 9}}, 1, true, 9},
	}
	for w in witnesses {
		c := new(fr.Usage_Collector)
		defer free(c)
		for s in w.steps {
			u := agent.Usage{}
			if s.present {
				u.present = {.Input}
				u.input_tokens = s.value
			}
			ticket := tk(s.serial)
			fr.usage_collect(c, RUN, ticket, snap(ticket, u), false)
		}
		totals, code := fu.settle(c, RUN, context.allocator)
		testing.expect_value(t, code, fr.Code.None)
		testing.expect(t, !c.failed)
		testing.expect_value(t, totals.attempts, w.attempts)
		testing.expect_value(t, totals.input.known, w.known)
		if w.known {
			testing.expect_value(t, totals.input.sum, w.sum)
		}
	}
}
