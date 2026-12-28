#+build darwin
#+test
package runhost

import "core:testing"
import fr "../flowrun"
import rs "../runstate"

@(test)
effective_timeout_distinguishes_joined_failure_from_uncertainty :: proc(t: ^testing.T) {
	session, serr := new(Session)
	if !testing.expect(t, serr == nil) {return}
	defer free(session)
	job, jerr := new(fr.Job)
	if !testing.expect(t, jerr == nil) {return}
	defer free(job)
	job.eff.kind = .Agent
	job.status = .Timed_Out
	job.scalars = {valid = true, cleanup = .Succeeded, reason = .Timed_Out}
	testing.expect_value(t, effective_timeout_outcome(session, job), rs.Outcome.None)

	bound: Effective_Launch
	session.effective_values = &bound
	testing.expect_value(t, effective_timeout_outcome(session, job), rs.Outcome.Timeout)
	job.scalars.unknown_outcome = true
	testing.expect_value(t, effective_timeout_outcome(session, job), rs.Outcome.None)
	job.scalars.unknown_outcome = false
	job.scalars.tools_ran = true
	testing.expect_value(t, effective_timeout_outcome(session, job), rs.Outcome.None)
	job.scalars.tools_ran = false
	job.scalars.cleanup = .Failed
	testing.expect_value(t, effective_timeout_outcome(session, job), rs.Outcome.None)
	job.scalars = {}
	job.nonlaunch = true
	testing.expect_value(t, effective_timeout_outcome(session, job), rs.Outcome.Timeout)
}
