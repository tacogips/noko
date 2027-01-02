#+test
package local

// Usage handoff through the local bridge. A successful recovery substitution
// has no adapter outcome and is excluded. An accepted agent job without a
// capture latches an accounting defect that the settlement turns into
// `.Internal`. Synthetic drivers only.

import "core:testing"
import fp ".."
import fr "../../flowrun"

@(private)
test_start_ok :: proc(ctx: rawptr, slot: ^Slot) -> bool {
 complete(slot, .Ok, transmute([]u8)string("reply"))
 return true
}

@(test)
execute_usage_collector_recovery_and_missing_capture :: proc(t: ^testing.T) {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"hello"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":"hi "},"failurePolicy":{"kind":"advisory","text":"fallback"}},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"end"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 caps := fp.Capabilities{roles={.Compute,.Assistant}, agent=true}
 grant := fr.Grant{executable="/bin/test", working_dir="/tmp", home="/tmp"}
 collector := new(fr.Usage_Collector)
 defer free(collector)
 cfg := fr.Run_Config{run_id=1, max_steps=10, deadline_ms=100, grant=&grant, usage=collector}

 state := Driver_Test{}
 recovered, diag := execute(&p, caps, cfg, Driver{ctx=&state, now_ms=clock, start=test_start, join=test_join}, nil, context.allocator)
 testing.expect_value(t, diag.code, fp.Code.None)
 testing.expect_value(t, recovered.code, fr.Code.None)
 testing.expect_value(t, string(fr.result_bytes(&recovered)), "fallback")
 testing.expect_value(t, collector.count, u32(0))
 testing.expect(t, !collector.failed)
 fr.run_result_release(&recovered)

 ok_state := Driver_Test{}
 accepted, diag2 := execute(&p, caps, cfg, Driver{ctx=&ok_state, now_ms=clock, start=test_start_ok, join=test_join}, nil, context.allocator)
 testing.expect_value(t, diag2.code, fp.Code.None)
 testing.expect_value(t, accepted.code, fr.Code.None)
 testing.expect_value(t, collector.count, u32(0))
 testing.expect(t, collector.failed)
 fr.run_result_release(&accepted)
}
