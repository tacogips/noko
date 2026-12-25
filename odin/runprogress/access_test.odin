#+test
package runprogress

import "core:testing"
import fr "../flowrun"

// T9 / A9. A turn whose tool ran never reports that nothing is outstanding, so
// a stopped turn cannot be replaced.
@(test)
test_tools_ran_never_none_outstanding :: proc(t: ^testing.T) {
	clean := 0
	for reason in fr.Reason_Class {
		for cleanup in fr.Cleanup_Class {
			for receipt in ([]bool{false, true}) {
				j := fr.Job_Scalars{valid = true, reason = reason, cleanup = cleanup, turn_ran = true, turn_completed = receipt, tools_ran = true}
				testing.expect(t, map_job(j).effects != .None_Outstanding)
				j.tools_ran = false
				if map_job(j).effects == .None_Outstanding {clean += 1}
			}
		}
	}
	// The same scalars without a tool do reach None_Outstanding.
	testing.expect(t, clean > 0)
}
