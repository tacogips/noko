#+test
#+build darwin
package adapter

// The concrete Claude Code path through the real shipped driver. scripts/check-noko.sh
// builds Miko's offline fixture (a fake `claude` that makes no network access and reads
// no credentials) and passes its absolute path as NOKO_ADAPTER_FIXTURE. The directory
// `ok` beside it exists and is empty. Without the define these tests fail, not skip.

import "core:fmt"
import "core:strings"
import "core:testing"
import agent "../../vendor/miko/agent"

FIXTURE :: #config(NOKO_ADAPTER_FIXTURE, "")

fixture_dir :: proc() -> string {
	path := FIXTURE
	i := strings.last_index_byte(path, '/')
	if i < 0 {
		return ""
	}
	return path[:i]
}

claude_env := [?]agent.Env_Entry{{"PATH", "/usr/bin:/bin"}, {"HOME", "/home/test"}}

@(test)
test_claude_fixture_completes_with_full_evidence :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURE != "", "NOKO_ADAPTER_FIXTURE must be set by scripts/check-noko.sh") {
		return
	}
	work := fmt.tprintf("%s/ok", fixture_dir())
	auth := authorize(test_identity(), .Claude_Code, .Deny_All)
	step := Step{identity = test_identity(), route = .Claude_Code, permission = .Deny_All, prompt = "hello"}
	launch := Launch{executable = FIXTURE, working_dir = work, env = claude_env[:]}
	c := Collector{}
	out := run_claude_step(step, &auth, launch, Limits{}, collector_sink(&c), agent.Cancel{}, context.allocator)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.evidence, ALL_EVIDENCE)
	testing.expect_value(t, out.result_text, "Hello")
	testing.expect_value(t, out.stop, Stop_Class.Completed)
	testing.expect_value(t, out.counts.opens, u32(1))
	testing.expect_value(t, out.counts.prompts, u32(1))
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect(t, out.turn_completed && !out.cleanup_failed && !out.unknown_outcome, "flags")
	testing.expect_value(t, auth.state, Auth_State.Spent)
	testing.expect(t, c.events > 0, "the host sink saw the stream")
	testing.expect(t, !c.bad_text && !c.marker_seen, "no diagnostics text")

	// A second dispatch with the same authorization never reaches the process.
	out2 := run_claude_step(step, &auth, launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	defer free_step_outcome(&out2, context.allocator)
	testing.expect_value(t, out2.reason, Reason.Duplicate_Dispatch)
	testing.expect_value(t, out2.counts, Counts{})
}

@(test)
test_claude_missing_executable_is_a_process_failure :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURE != "", "NOKO_ADAPTER_FIXTURE must be set by scripts/check-noko.sh") {
		return
	}
	// An absolute path next to the fixture that does not exist, and the existing
	// empty working directory. posix_spawn fails in prompt with ENOENT.
	missing := fmt.tprintf("%s/does-not-exist", fixture_dir())
	work := fmt.tprintf("%s/ok", fixture_dir())
	auth := authorize(test_identity(), .Claude_Code, .Deny_All)
	step := Step{identity = test_identity(), route = .Claude_Code, permission = .Deny_All, prompt = "hello"}
	launch := Launch{executable = missing, working_dir = work, env = claude_env[:]}
	out := run_claude_step(step, &auth, launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Process_Failed)
	testing.expect_value(t, out.category, Category.Provider_Error)
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.Process)
	testing.expect_value(t, out.code, i64(2)) // ENOENT
	testing.expect_value(t, out.counts.opens, u32(1))
	testing.expect_value(t, out.counts.prompts, u32(1))
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect(t, !out.unknown_outcome, "nothing was written to a process")
	testing.expect(t, out.result_text == "", "no result on failure")
	testing.expect_value(t, auth.state, Auth_State.Spent)
}

@(test)
test_claude_path_rejects_other_requests_before_any_process :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURE != "", "NOKO_ADAPTER_FIXTURE must be set by scripts/check-noko.sh") {
		return
	}
	work := fmt.tprintf("%s/ok", fixture_dir())
	launch := Launch{executable = FIXTURE, working_dir = work, env = claude_env[:]}
	step := Step{identity = test_identity(), route = .Claude_Code, permission = .Deny_All, prompt = "hello"}

	// Escalation: a request above the grant is refused with no process.
	auth := authorize(test_identity(), .Claude_Code, .Unspecified)
	out := run_claude_step(step, &auth, launch, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Permission_Required)
	testing.expect_value(t, out.counts, Counts{})
	free_step_outcome(&out, context.allocator)

	// A bare executable name is never resolved through PATH by the adapter.
	auth = authorize(test_identity(), .Claude_Code, .Deny_All)
	bare := Launch{executable = "claude", working_dir = work, env = claude_env[:]}
	out = run_claude_step(step, &auth, bare, Limits{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Invalid_Executable)
	testing.expect_value(t, out.counts, Counts{})
	free_step_outcome(&out, context.allocator)

	// Invalid limits are refused (the driver timeout is derived only from valid ones).
	auth = authorize(test_identity(), .Claude_Code, .Deny_All)
	out = run_claude_step(step, &auth, launch, Limits{deadline_ms = max(u64)}, agent.Event_Sink{}, agent.Cancel{}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Invalid_Limits)
	free_step_outcome(&out, context.allocator)
}
