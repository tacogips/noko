package catalog

import "core:mem"
import "core:os"
import fp "../flowplan"
import host "../planhost"

// The returned plan owns its decoded data. The caller releases it with
// flowplan.release; source and bindings remain borrowed only during this call.
compile_candidate :: proc(id: string, source: []u8, caps: fp.Capabilities, a: mem.Allocator) -> (fp.Plan, fp.Diagnostic, Error) {
 if !valid_id(id) || len(source) > default_limits().max_item_bytes { return nil, {}, .Invalid_Input }
 plan, diagnostic := host.open(source, nil, caps, a)
 if diagnostic.code != .None { return nil, diagnostic, .Invalid_Input }
 summary, ok := fp.summary(&plan)
 if !ok || summary.id != id {
  fp.release(&plan)
  return nil, {}, .Invalid_Input
 }
 view: host.View
 diagnostic = host.project(&plan, &view)
 if diagnostic.code != .None {
  fp.release(&plan)
  return nil, diagnostic, .Invalid_Input
 }
 return plan, {}, .None
}

@(private)
candidate_caps :: proc() -> fp.Capabilities {
 // Keep the import referenced in ordinary builds as well as probe builds.
 _ = os.get_env_alloc
 when #config(NOKO_CATALOG_PROBE, false) {
  driver := os.get_env_alloc("NOKO_CATALOG_TEST_DRIVER", context.allocator)
  defer delete(driver)
  return host.local_caps(driver == "private-fanout-v1")
 }
 return host.local_caps(false)
}
