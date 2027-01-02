#+test
package providers

import "core:fmt"
import "core:testing"

@(test)
test_configured_decision_selection :: proc(t: ^testing.T) {
 rev := u64(7)
 configured := fmt.tprintf("%d", rev)
 records := [2]Decision_Service{
  {true, "first", .OpenRouter, configured, "http://127.0.0.1:31/api", .Other, rev},
  {true, "second", .TypeSafe, configured, "http://127.0.0.1:31/v1", .Other, rev},
 }
 result, found := select_decision(records[:], "typesafe", configured)
 testing.expect(t, found && result == records[1])
 _, found = select_decision(records[:], "", configured)
 testing.expect(t, !found)
 _, found = select_decision(records[:1], "", configured)
 testing.expect(t, found)
 records[1].driver = .OpenRouter
 _, found = select_decision(records[:], "openrouter", configured)
 testing.expect(t, !found)
 records[1].id = records[0].id
 records[1].driver = .TypeSafe
 _, found = select_decision(records[:], "typesafe", configured)
 testing.expect(t, !found)
}
