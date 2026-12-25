#+test
#+build darwin
package runhost

import "core:testing"
import rs "../runstate"

// The projection shared by the CLI and the runtime GraphQL host: three allowed
// values, nothing else, and the CLI's cause names.
@(test)
session_status_projects_only_id_revision_and_cause :: proc(t: ^testing.T) {
 nonterminal := session_status(Receipt_Data{run_id = 7, revision = 3})
 testing.expect_value(t, nonterminal, Session_Status{session_id = 7, revision = 3})
 testing.expect(t, !nonterminal.terminal && nonterminal.cause == "")
 for cause in rs.Cause {
  if cause == .None { continue }
  status := session_status(Receipt_Data{run_id = 9, revision = 12, terminal = rs.Terminal{cause = cause}})
  testing.expect(t, status.terminal)
  testing.expect_value(t, status.cause, cause_name(cause))
  testing.expect_value(t, status.session_id, u64(9))
  testing.expect_value(t, status.revision, u64(12))
 }
}
