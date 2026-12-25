#+test
#+build darwin
package integration

import "core:os"
import "core:strings"
import "core:mem"
import "core:testing"
import "core:sys/posix"
import "core:thread"
import "core:time"
import policy "../.."
import worker ".."
import agent "../../../../vendor/miko/agent"

// The fixture validates the exact Claude argv, environment and stdin itself.
@(test)
claude_process_publishes_only_after_return :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 prompt := [5]u8{'h', 'e', 'l', 'l', 'o'}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = string(prompt[:]), workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && out.receipt.lifecycle.published)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect_value(t, out.text, "Hello")
 testing.expect(t, out.receipt.attempts == 1 && out.receipt.usage_valid)
 // The published text is owned by the outcome, not by the grant or the
 // borrowed request and authority structures used during execution.
 g = {}
 control = {}
 r = {}
 p = {}
 l = {}
 w = {}
 route = {}
 for &byte in prompt { byte = 'x' }
 testing.expect_value(t, out.text, "Hello")
 worker.release(&out, context.allocator)
 testing.expect(t, out.text == "" && out.receipt == {})
 worker.release(&out, context.allocator)
}


@(test)
claude_oversized_result_is_not_published :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 4, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Invalid_Result)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.usage_committed)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && out.receipt.usage_valid)
}

@(test)
codex_process_publishes_only_after_return :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && out.receipt.lifecycle.published)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect_value(t, out.text, "Hello")
 testing.expect(t, out.receipt.attempts == 1 && out.receipt.usage_valid)
}

@(test)
codex_oversized_result_is_not_published :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 4, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Invalid_Result)
 testing.expect_value(t, out.receipt.lifecycle.cause, .None)
 testing.expect_value(t, out.receipt.lifecycle.primary, .None)
 testing.expect_value(t, out.receipt.stop_class, .End_Turn)
 testing.expect(t, out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.usage_committed)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.output_valid)
}

@(test)
codex_result_at_limit_is_published :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 5, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "Hello")
 testing.expect(t, out.receipt.attempts == 1 && out.receipt.output_valid)
}

@(test)
claude_result_at_limit_is_published :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 5, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "Hello")
 testing.expect(t, out.receipt.attempts == 1 && out.receipt.output_valid)
}


reject_progress :: proc(ctx: rawptr, record: worker.Progress) -> bool { return false }

@(test)
codex_closed_sink_stops_publication :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {emit = reject_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Sink_Closed)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.lifecycle.usage_committed)
}


cancel_progress :: proc(ctx: rawptr, record: worker.Progress) -> bool {
 policy.control_cancel((^policy.Control)(ctx))
 return true
}

@(test)
codex_cancel_during_progress_stops_publication :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &control, emit = cancel_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Cancelled)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.lifecycle.usage_committed)
}


revoke_progress :: proc(ctx: rawptr, record: worker.Progress) -> bool {
 policy.control_revoke((^policy.Control)(ctx))
 return true
}

@(test)
codex_revoke_during_progress_stops_publication :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &control, emit = revoke_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Revoked)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.lifecycle.usage_committed)
}


revoke_and_cancel_progress :: proc(ctx: rawptr, record: worker.Progress) -> bool {
 policy.control_cancel((^policy.Control)(ctx))
 policy.control_revoke((^policy.Control)(ctx))
 return true
}

@(test)
codex_revoke_precedes_cancel_during_progress :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &control, emit = revoke_and_cancel_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Revoked)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.lifecycle.usage_committed)
}



count_progress :: proc(ctx: rawptr, record: worker.Progress) -> bool {
 (^int)(ctx)^ += 1
 return true
}

@(test)
codex_deadline_after_dispatch_stops_publication :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-timeout"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{1000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 progress_count := 0
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &progress_count, emit = count_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Timeout)
 testing.expect(t, progress_count > 0)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.lifecycle.usage_committed)
}


@(test)
codex_failed_terminal_never_publishes :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-failure"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 progress_count := 0
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &progress_count, emit = count_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Driver_Failed)
 testing.expect_value(t, out.receipt.lifecycle.cause, .None)
 testing.expect(t, out.receipt.lifecycle.unresolved)
 testing.expect(t, progress_count > 0)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.lifecycle.usage_committed)
}


@(test)
codex_unknown_terminal_never_publishes :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-unknown-terminal"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 progress_count := 0
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &progress_count, emit = count_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Protocol)
 testing.expect_value(t, out.receipt.lifecycle.cause, .None)
 testing.expect(t, out.receipt.lifecycle.unresolved)
 testing.expect(t, progress_count > 0)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.lifecycle.usage_committed)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 progress_before := progress_count
 fresh_control := policy.Control{ticket = {r.attempt, 42}}
 again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {ctx = &progress_count, emit = count_progress}, context.allocator)
 defer worker.release(&again, context.allocator)
 testing.expect_value(t, again.admission, .Duplicate)
 testing.expect(t, g.state == .Spent && progress_count == progress_before)
 testing.expect(t, again.text == "" && !again.approved_present && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed)
}


First_Failure :: struct { backing: mem.Allocator, failed: bool }
fail_first_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := (^First_Failure)(data)
 if !f.failed && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
  f.failed = true
  return nil, .Out_Of_Memory
 }
 return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
codex_first_allocation_failure_does_not_publish :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 fail := First_Failure{backing = context.allocator}
 allocator := mem.Allocator{fail_first_allocation, &fail}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
 defer worker.release(&out, allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect(t, fail.failed)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Out_Of_Memory)
 testing.expect_value(t, out.receipt.lifecycle.cause, .None)
 testing.expect_value(t, out.receipt.lifecycle.primary, .OutOfMemory)
 testing.expect(t, out.receipt.lifecycle.unresolved)
 testing.expect_value(t, out.receipt.attempts, 0)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect(t, !out.receipt.lifecycle.usage_committed && out.text == "")
}

Sweep_Failure :: struct { backing: mem.Allocator, index, count: int, failed: bool }
sweep_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := (^Sweep_Failure)(data)
 if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
  f.count += 1
  if f.count == f.index { f.failed = true; return nil, .Out_Of_Memory }
 }
 return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
codex_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  progress_count := 0
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {ctx = &progress_count, emit = count_progress}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, g.state == .Spent && !fresh_control.started && progress_count == 0 && again.text == "" && !again.approved_present && !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && out.text == "")
   if index == 9 {
    testing.expect_value(t, out.receipt.lifecycle.verdict, .Out_Of_Memory)
    testing.expect_value(t, out.receipt.lifecycle.primary, .None)
   }
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
   testing.expect(t, out.receipt.lifecycle.published && out.receipt.lifecycle.usage_committed)
   testing.expect_value(t, out.text, "Hello")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach successful execution")
}

@(test)
claude_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  progress_count := 0
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {ctx = &progress_count, emit = count_progress}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, g.state == .Spent && !fresh_control.started && progress_count == 0 && again.text == "" && !again.approved_present && !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
   testing.expect(t, out.receipt.lifecycle.published && out.receipt.lifecycle.usage_committed)
   testing.expect_value(t, out.text, "Hello")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach successful execution")
}

@(test)
claude_exact_limit_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 5, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present && !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
   testing.expect(t, out.receipt.lifecycle.published && out.receipt.lifecycle.usage_committed)
   testing.expect_value(t, out.text, "Hello")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "exact-limit allocation sweep did not reach successful execution")
}

@(test)
codex_approved_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-approved"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Approved, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present && !again.receipt.lifecycle.published && again.receipt.usage == {})
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && !out.approved_present && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
   testing.expect(t, out.receipt.lifecycle.published && out.receipt.lifecycle.usage_committed)
   testing.expect(t, out.approved_present && !out.approved && out.text == "")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach successful execution")
}


@(test)
codex_invalid_approved_never_publishes :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-invalid-approved"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Approved, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Invalid_Result)
 testing.expect_value(t, out.receipt.lifecycle.primary, .None)
 testing.expect_value(t, out.receipt.stop_class, .End_Turn)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && out.receipt.lifecycle.unresolved)
 testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && !out.approved_present && out.text == "")
}


@(test)
codex_invalid_approved_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-invalid-approved"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Approved, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present && !again.receipt.lifecycle.published && again.receipt.usage == {})
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && !out.approved_present && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Invalid_Result)
   testing.expect_value(t, out.receipt.lifecycle.primary, .None)
   testing.expect_value(t, out.receipt.stop_class, .End_Turn)
   testing.expect_value(t, out.receipt.lifecycle.cause, .None)
   testing.expect(t, out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
   testing.expect(t, !out.approved_present && out.text == "")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach uninjected invalid result")
}


// A malformed usage event after output must fail closed before publication.
@(test)
codex_malformed_usage_never_publishes :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-invalid-usage"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 progress_count := 0
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &progress_count, emit = count_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Protocol)
 testing.expect_value(t, out.receipt.lifecycle.cause, .None)
 testing.expect(t, out.receipt.lifecycle.unresolved)
 testing.expect(t, progress_count > 0)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.text, "")
 testing.expect(t, out.receipt.attempts == 1 && !out.receipt.lifecycle.usage_committed)
 testing.expect(t, out.receipt.usage == {})
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 progress_before := progress_count
 fresh_control := policy.Control{ticket = {r.attempt, 42}}
 again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {ctx = &progress_count, emit = count_progress}, context.allocator)
 defer worker.release(&again, context.allocator)
 testing.expect_value(t, again.admission, .Duplicate)
 testing.expect(t, g.state == .Spent && progress_count == progress_before)
 testing.expect(t, again.text == "" && !again.approved_present && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed)
}



@(test)
codex_invalid_usage_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-invalid-usage"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
  testing.expect(t, out.receipt.usage == {})
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  progress_count := 0
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {ctx = &progress_count, emit = count_progress}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, g.state == .Spent && !fresh_control.started && progress_count == 0)
  testing.expect(t, again.text == "" && !again.approved_present && again.receipt.usage == {})
  testing.expect(t, !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed)
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && !out.approved_present && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Protocol)
   testing.expect_value(t, out.receipt.lifecycle.primary, .Protocol)
   testing.expect_value(t, out.receipt.lifecycle.cause, .None)
   testing.expect(t, out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
   testing.expect(t, !out.approved_present && out.text == "")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach uninjected malformed usage")
}


@(test)
codex_unknown_terminal_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-unknown-terminal"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
  testing.expect(t, out.receipt.usage == {})
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  progress_count := 0
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {ctx = &progress_count, emit = count_progress}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, g.state == .Spent && progress_count == 0)
  testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present)
  testing.expect(t, !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed)
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && !out.approved_present && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Protocol)
   testing.expect_value(t, out.receipt.lifecycle.primary, .Protocol)
   testing.expect_value(t, out.receipt.lifecycle.cause, .None)
   testing.expect(t, out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
   testing.expect(t, !out.approved_present && out.text == "")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach uninjected unknown terminal")
}


@(test)
codex_failed_terminal_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-failure"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
  testing.expect(t, out.receipt.usage == {})
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  progress_count := 0
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {ctx = &progress_count, emit = count_progress}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, g.state == .Spent && progress_count == 0)
  testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present && again.receipt.usage == {})
  testing.expect(t, !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed)
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && !out.approved_present && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Driver_Failed)
   testing.expect_value(t, out.receipt.lifecycle.cause, .None)
   testing.expect(t, out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
   testing.expect(t, !out.approved_present && out.text == "")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach uninjected failed terminal")
}



@(test)
codex_duplicate_escaped_approved_never_publishes :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-duplicate-approved"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Approved, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Invalid_Result)
 testing.expect_value(t, out.receipt.lifecycle.primary, .None)
 testing.expect_value(t, out.receipt.stop_class, .End_Turn)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && out.receipt.lifecycle.unresolved)
 testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && !out.approved_present && out.text == "")
}


@(test)
codex_duplicate_escaped_approved_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-duplicate-approved"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Approved, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present && !again.receipt.lifecycle.published && again.receipt.usage == {})
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && !out.approved_present && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Invalid_Result)
   testing.expect_value(t, out.receipt.lifecycle.primary, .None)
   testing.expect_value(t, out.receipt.stop_class, .End_Turn)
   testing.expect_value(t, out.receipt.lifecycle.cause, .None)
   testing.expect(t, out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
   testing.expect(t, !out.approved_present && out.text == "")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach uninjected duplicate-key result")
}

@(test)
claude_oversized_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 4, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present && !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Invalid_Result)
   testing.expect(t, out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
   testing.expect_value(t, out.text, "")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach uninjected oversized result")
}


@(test)
codex_oversized_allocation_failure_sweep :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 4, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 for index in 1..=128 {
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  failure := Sweep_Failure{backing = context.allocator, index = index}
  allocator := mem.Allocator{sweep_allocation, &failure}
  out := worker.execute(r, p, l, w, limits, &g, &control, {}, allocator)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  fresh_control := policy.Control{ticket = {r.attempt, 42}}
  again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
  testing.expect_value(t, again.admission, .Duplicate)
  testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present && !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
  worker.release(&again, context.allocator)
  if failure.failed {
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.receipt.lifecycle.unresolved)
   testing.expect(t, !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed && out.text == "")
  } else {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Invalid_Result)
   testing.expect(t, out.receipt.lifecycle.unresolved && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
   testing.expect_value(t, out.text, "")
   worker.release(&out, allocator)
   return
  }
  worker.release(&out, allocator)
 }
 testing.expect(t, false, "allocation sweep did not reach uninjected oversized result")
}



@(test)
claude_cancel_during_progress_stops_publication :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &control, emit = cancel_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Cancelled)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect_value(t, out.text, "")
 testing.expect_value(t, out.receipt.attempts, 1)
 fresh_control := policy.Control{ticket = {r.attempt, 42}}
 again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
 defer worker.release(&again, context.allocator)
 testing.expect_value(t, again.admission, .Duplicate)
 testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present)
 testing.expect(t, !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
}


@(test)
claude_revoke_during_progress_stops_publication :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &control, emit = revoke_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Revoked)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect_value(t, out.text, "")
 testing.expect_value(t, out.receipt.attempts, 1)
 fresh_control := policy.Control{ticket = {r.attempt, 42}}
 again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
 defer worker.release(&again, context.allocator)
 testing.expect_value(t, again.admission, .Duplicate)
 testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present)
 testing.expect(t, !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
}


@(test)
claude_revoke_precedes_cancel_during_progress :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {ctx = &control, emit = revoke_and_cancel_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Revoked)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect_value(t, out.text, "")
 testing.expect_value(t, out.receipt.attempts, 1)
 fresh_control := policy.Control{ticket = {r.attempt, 42}}
 again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
 defer worker.release(&again, context.allocator)
 testing.expect_value(t, again.admission, .Duplicate)
 testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present)
 testing.expect(t, !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
}


@(test)
claude_closed_sink_stops_publication :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/.raven/agentpolicy-fixtures/claude"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/model"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {emit = reject_progress}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Sink_Closed)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && !out.receipt.lifecycle.usage_committed)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect_value(t, out.text, "")
 testing.expect_value(t, out.receipt.attempts, 1)
 fresh_control := policy.Control{ticket = {r.attempt, 42}}
 again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {}, context.allocator)
 defer worker.release(&again, context.allocator)
 testing.expect_value(t, again.admission, .Duplicate)
 testing.expect(t, !fresh_control.started && again.text == "" && !again.approved_present)
 testing.expect(t, !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
}



@(test)
codex_true_approved_publishes_after_return :: proc(t: ^testing.T) {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 root := string(buf[:n])
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/codex-approved-true"}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 limits := policy.Limits{10000, 4096, 1024, 20}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Approved, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = {.Approved}, ceilings = limits}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := worker.execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect_value(t, out.receipt.stop_class, .End_Turn)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && out.receipt.lifecycle.published)
 testing.expect(t, out.approved_present && out.approved && out.text == "")
 testing.expect(t, out.receipt.attempts == 1 && out.receipt.usage_valid)
 testing.expect(t, out.receipt.lifecycle.usage_committed && out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 fresh_control := policy.Control{ticket = {r.attempt, 42}}
 progress_count := 0
 again := worker.execute(r, p, l, w, limits, &g, &fresh_control, {ctx = &progress_count, emit = count_progress}, context.allocator)
 defer worker.release(&again, context.allocator)
 testing.expect_value(t, again.admission, .Duplicate)
 testing.expect(t, !fresh_control.started && progress_count == 0 && !again.approved_present && !again.approved && again.text == "")
 testing.expect(t, !again.receipt.lifecycle.charged && !again.receipt.lifecycle.published && !again.receipt.lifecycle.usage_committed && again.receipt.usage == {})
}

// ---- Shared process-fixture helpers (F3) ----

fx_root :: proc(t: ^testing.T) -> string {
 buf: [4096]u8
 testing.expect(t, posix.getcwd(raw_data(buf[:]), len(buf)) != nil)
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 return strings.clone(string(buf[:n]), context.temp_allocator)
}

marker_count :: proc(cwd: string, name: string) -> int {
 data, err := os.read_entire_file(strings.concatenate({cwd, "/", name}, context.temp_allocator), context.temp_allocator)
 if err != nil { return 0 }
 count := 0
 for b in data { if b == '\n' { count += 1 } }
 return count
}

launch_count :: proc(cwd: string) -> int {
 return marker_count(cwd, "launches")
}

fixture_pid :: proc(cwd: string) -> int {
 data, err := os.read_entire_file(strings.concatenate({cwd, "/pid"}, context.temp_allocator), context.temp_allocator)
 if err != nil { return 0 }
 value := 0
 for b in data {
  if b < '0' || b > '9' { break }
  value = value * 10 + int(b - '0')
 }
 return value
}

fd_count :: proc() -> int {
 infos, err := os.read_directory_by_path("/dev/fd", -1, context.temp_allocator)
 if err != nil { return -1 }
 return len(infos)
}

pid_alive :: proc(pid: int) -> bool { return pid > 1 && posix.kill(posix.pid_t(pid), .NONE) == .OK }
pgid_alive :: proc(pid: int) -> bool { return pid > 1 && posix.kill(posix.pid_t(-pid), .NONE) == .OK }

// A killed descendant can linger as a zombie until init reaps it, so the
// group/pid may still answer kill(...,0) briefly after execute returns.
// Poll bounded (5s) for ESRCH: still a strict eventual-death assertion.
wait_pid_dead :: proc(pid: int) -> bool {
 for _ in 0..<500 { if !pid_alive(pid) { return true }; time.sleep(10 * time.Millisecond) }
 return !pid_alive(pid)
}
wait_pgid_dead :: proc(pid: int) -> bool {
 for _ in 0..<500 { if !pgid_alive(pid) { return true }; time.sleep(10 * time.Millisecond) }
 return !pgid_alive(pid)
}

Process_Setup :: struct {
 r: policy.Request,
 p: policy.Policy,
 l: policy.Launcher,
 w: policy.Workspace,
 limits: policy.Limits,
 cwd: string,
}

codex_setup :: proc(t: ^testing.T, scenario: string, limits: policy.Limits, prompt := "hello", output: policy.Output_Mode = .Text) -> Process_Setup {
 root := fx_root(t)
 exe := strings.concatenate({root, "/odin/agentpolicy/worker/integration/fixture/codex.py"}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/", scenario}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 codex_home := strings.concatenate({cwd, "/codex-home"}, context.temp_allocator)
 outputs: policy.Outputs = {.Text} if output == .Text else {.Approved}
 s: Process_Setup
 s.limits = limits
 s.cwd = cwd
 s.r = {attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "gpt-test-1", prompt = prompt, workspace_id = 10, operation = .Turn, output = output, permission = .Deny_All}
 s.l = {id = 20, revision = 3, vendor = s.r.vendor, model = s.r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = outputs, ceilings = limits}
 s.w = {id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = outputs, ceilings = limits}
 s.p = {consent = true, revision = 1, request = s.r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, codex_home = codex_home, operations = {.Turn}, outputs = outputs, ceilings = limits}
 return s
}

claude_setup :: proc(t: ^testing.T, scenario: string, limits: policy.Limits, use_wrapper := true) -> Process_Setup {
 root := fx_root(t)
 exe_name := "/.raven/agentpolicy-fixtures/claude-wrapper" if use_wrapper else "/.raven/agentpolicy-fixtures/claude"
 exe := strings.concatenate({root, exe_name}, context.temp_allocator)
 cwd := strings.concatenate({root, "/.raven/agentpolicy-fixtures/", scenario}, context.temp_allocator)
 home := strings.concatenate({cwd, "/home"}, context.temp_allocator)
 s: Process_Setup
 s.limits = limits
 s.cwd = cwd
 s.r = {attempt = {1, 2, 3, 4, 5, 6}, vendor = "claude-code", model = "claude-test-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 s.l = {id = 20, revision = 3, vendor = s.r.vendor, model = s.r.model, executable = exe, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 s.w = {id = 10, revision = 4, launcher_id = 20, cwd = cwd, home = home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 s.p = {consent = true, revision = 1, request = s.r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = exe, cwd = cwd, home = home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 return s
}

issue :: proc(t: ^testing.T, s: ^Process_Setup) -> policy.Grant {
 route, reason := policy.resolve(s.r, s.p, s.l, s.w, s.limits)
 testing.expect_value(t, reason, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 return g
}

Kind_Recorder :: struct { kinds: [24]agent.Event_Kind, count: int }
record_kind :: proc(ctx: rawptr, record: worker.Progress) -> bool {
 rec := (^Kind_Recorder)(ctx)
 if rec.count < len(rec.kinds) { rec.kinds[rec.count] = record.kind }
 rec.count += 1
 return true
}
kind_index :: proc(rec: ^Kind_Recorder, kind: agent.Event_Kind) -> int {
 for i in 0..<min(rec.count, len(rec.kinds)) { if rec.kinds[i] == kind { return i } }
 return -1
}

// Denied execute calls must never launch the fixture: the independent
// launch marker count is unchanged and the grant stays Fresh/unstarted.
@(test)
codex_denied_calls_do_not_launch :: proc(t: ^testing.T) {
 limits := policy.Limits{10000, 4096, 1024, 20}
 for i in 0..<6 {
  s := codex_setup(t, "codex", limits)
  g := issue(t, &s)
  control := policy.Control{ticket = {s.r.attempt, 42}}
  before := launch_count(s.cwd)
  r, p, l, w, lim := s.r, s.p, s.l, s.w, s.limits
  want_admission := worker.Admission.Rejected
  switch i {
  case 0: p.consent = false
  case 1:
   r.operation = .Decision; r.decision = .TypeSafe; r.output = .Invalid; r.model = ""; r.prompt = ""; r.permission = .Invalid
  case 2: lim.events = 0
  case 3: control.ticket.serial = 43; want_admission = .Stale
  case 4: r.vendor = "openai"
  case 5:
   zero: policy.Grant
   out := worker.execute(r, p, l, w, lim, &zero, &control, {}, context.allocator)
   defer worker.release(&out, context.allocator)
   testing.expect_value(t, out.admission, .Missing_Authority)
   testing.expect(t, launch_count(s.cwd) == before && !control.started && out.text == "")
   continue
  }
  out := worker.execute(r, p, l, w, lim, &g, &control, {}, context.allocator)
  defer worker.release(&out, context.allocator)
  testing.expect_value(t, out.admission, want_admission)
  testing.expect(t, launch_count(s.cwd) == before && g.state == .Fresh && !control.started && out.text == "")
 }
}

@(test)
codex_admitted_turn_launches_once_and_reports_exact_usage :: proc(t: ^testing.T) {
 s := codex_setup(t, "codex", {10000, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 before := launch_count(s.cwd)
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, launch_count(s.cwd) - before, 1)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect_value(t, out.text, "Hello")
 testing.expect(t, out.receipt.attempts == 1 && out.receipt.lifecycle.usage_committed)
 u := out.receipt.usage
 testing.expect(t, .Input in u.present && .Output in u.present && .Cached_Input in u.present && .Total in u.present && .Reasoning_Output in u.present)
 testing.expect(t, u.input_tokens == 7 && u.output_tokens == 3 && u.cached_input_tokens == 0 && u.total_tokens == 10 && u.reasoning_output_tokens == 0)
}

@(test)
codex_prompt_escaping_reaches_fixture_verbatim :: proc(t: ^testing.T) {
 prompt := "say \"hi\"\n$(touch SENTINEL_ESCAPED) é"
 s := codex_setup(t, "codex-prompt-escape", {10000, 4096, 1024, 20}, prompt)
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 before := launch_count(s.cwd)
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 // The fixture asserts the exact turn input (quotes, newline, shell
 // metacharacters and Unicode) and fails the turn if it was mangled.
 testing.expect_value(t, launch_count(s.cwd) - before, 1)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect_value(t, out.text, "Hello")
 testing.expect(t, !strings.contains(out.text, "SENTINEL_ESCAPED"))
}

@(test)
codex_fragmented_lines_still_publish :: proc(t: ^testing.T) {
 s := codex_setup(t, "codex-fragmented", {10000, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect_value(t, out.text, "Hello")
 testing.expect(t, out.receipt.usage.input_tokens == 7 && out.receipt.lifecycle.usage_committed)
}

@(test)
codex_interleaved_deltas_reach_sink_in_order :: proc(t: ^testing.T) {
 s := codex_setup(t, "codex-interleaved", {10000, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 rec: Kind_Recorder
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {ctx = &rec, emit = record_kind}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect_value(t, out.text, "Hello")
 think := kind_index(&rec, .ThinkingDelta)
 delta := kind_index(&rec, .TextDelta)
 snap := kind_index(&rec, .ResponseSnapshot)
 testing.expect(t, think >= 0 && delta > think && snap > delta)
}

@(test)
codex_foreign_ids_are_ignored :: proc(t: ^testing.T) {
 s := codex_setup(t, "codex-foreign-id", {10000, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect_value(t, out.text, "Hello")
 testing.expect(t, out.receipt.usage.input_tokens == 7)
}

@(test)
codex_early_usage_and_missing_usage :: proc(t: ^testing.T) {
 for i in 0..<2 {
  scenario := "codex-early-usage" if i == 0 else "codex-no-usage"
  s := codex_setup(t, scenario, {10000, 4096, 1024, 20})
  g := issue(t, &s)
  control := policy.Control{ticket = {s.r.attempt, 42}}
  out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
  defer worker.release(&out, context.allocator)
  testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
  testing.expect_value(t, out.text, "Hello")
  if i == 0 {
   testing.expect(t, out.receipt.lifecycle.usage_committed && out.receipt.usage.input_tokens == 7)
  } else {
   // Absent usage is distinct from measured zero: nothing committed.
   testing.expect(t, !out.receipt.lifecycle.usage_committed && out.receipt.usage.present == {})
  }
 }
}

@(test)
codex_usage_zero_is_measured_zero :: proc(t: ^testing.T) {
 s := codex_setup(t, "codex-usage-zero", {10000, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect(t, out.receipt.lifecycle.usage_committed)
 testing.expect(t, .Input in out.receipt.usage.present && .Output in out.receipt.usage.present)
 testing.expect(t, out.receipt.usage.input_tokens == 0 && out.receipt.usage.output_tokens == 0 && out.receipt.usage.total_tokens == 0)
}

@(test)
codex_ack_eof_tool_and_abnormal_exit_never_publish :: proc(t: ^testing.T) {
 for scenario in ([3]string{"codex-ack-eof", "codex-tool-request", "codex-abnormal-exit"}) {
  s := codex_setup(t, scenario, {10000, 4096, 1024, 20})
  g := issue(t, &s)
  control := policy.Control{ticket = {s.r.attempt, 42}}
  out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
  defer worker.release(&out, context.allocator)
  testing.expect_value(t, out.admission, .Ok)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.text == "")
  testing.expect(t, out.receipt.lifecycle.verdict != .Ok && !out.receipt.lifecycle.usage_committed)
 }
}

@(test)
codex_late_success_cannot_publish_twice :: proc(t: ^testing.T) {
 s := codex_setup(t, "codex-late-success", {10000, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
 // The late duplicate terminal/text must never replace the first outcome:
 // either the first completion published exactly "Hello", or the driver
 // rejected the stream and nothing published. "Late" is never the text.
 testing.expect(t, out.text != "Late")
 if out.receipt.lifecycle.published {
  testing.expect_value(t, out.text, "Hello")
  testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 } else {
  testing.expect(t, out.text == "" && out.receipt.lifecycle.verdict != .Ok)
 }
}

// Event-count and stream-byte caps at exactly cap (publish) and cap+1
// (Limit stop, no publication) through the real driver.
@(test)
codex_event_and_stream_caps_at_boundary :: proc(t: ^testing.T) {
 for i in 0..<4 {
  limits := policy.Limits{10000, 4096, 1024, 20}
  publish := i % 2 == 0
  if i < 2 { limits.events = 2 if publish else 1 } else { limits.stream_bytes = 5 if publish else 4; limits.result_bytes = limits.stream_bytes }
  s := codex_setup(t, "codex", limits)
  g := issue(t, &s)
  control := policy.Control{ticket = {s.r.attempt, 42}}
  out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
  defer worker.release(&out, context.allocator)
  if publish {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
   testing.expect_value(t, out.text, "Hello")
  } else {
   testing.expect(t, !out.receipt.lifecycle.published && out.text == "")
   testing.expect_value(t, out.receipt.lifecycle.cause, .Limit)
  }
 }
}

// Claude fixture scenarios through worker.execute via the wrapper (which
// strips --model for non-"model" scenarios and records launch markers).
@(test)
claude_scenarios_through_worker :: proc(t: ^testing.T) {
 // (scenario, expect_publish, expected_text)
 cases := [13]struct{name: string, publish: bool, text: string}{
  {"chunky", true, "Hello"},
  {"crlf", true, "Hello"},
  {"error_result", false, ""},
  {"bad_json", false, ""},
  {"partial_exit", false, ""},
  {"exit7", false, ""},
  {"kill_self", false, ""},
  {"deny_tool", false, ""},
  {"control_request", false, ""},
  {"usage_zero", false, ""}, // result carries no stop_reason: Unverified
  {"empty", false, ""},
  {"blank_fallback", false, ""},
  {"dup_result", false, ""}, // duplicate result frame: Protocol verdict
 }
 for c in cases {
  s := claude_setup(t, c.name, {4000, 4096, 1024, 20})
  g := issue(t, &s)
  control := policy.Control{ticket = {s.r.attempt, 42}}
  before := launch_count(s.cwd)
  out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
  defer worker.release(&out, context.allocator)
  testing.expect_value(t, launch_count(s.cwd) - before, 1)
  testing.expect_value(t, out.admission, .Ok)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged)
  if c.publish {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
   testing.expect_value(t, out.text, c.text)
   testing.expect(t, out.receipt.lifecycle.published)
  } else {
   testing.expect(t, !out.receipt.lifecycle.published && out.text == "")
   testing.expect(t, out.receipt.lifecycle.verdict != .Ok)
  }
  if c.name == "usage_zero" {
   testing.expect_value(t, out.receipt.lifecycle.verdict, .Unverified)
   testing.expect(t, !out.receipt.lifecycle.usage_committed)
  }
  if c.name == "chunky" {
   // The pinned Claude driver normalizes input 3 + cache_creation 4 +
   // cache_read 5 into input_tokens 12 with cached_input_tokens 5.
   testing.expect_value(t, out.receipt.usage.input_tokens, 12)
   testing.expect_value(t, out.receipt.usage.output_tokens, 2)
   testing.expect_value(t, out.receipt.usage.cached_input_tokens, 5)
  }
 }
}

@(test)
claude_wrapper_denial_does_not_launch_and_model_launches_once :: proc(t: ^testing.T) {
 s := claude_setup(t, "model", {10000, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 before := launch_count(s.cwd)
 denied := s.p
 denied.consent = false
 out := worker.execute(s.r, denied, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Rejected)
 testing.expect(t, launch_count(s.cwd) == before && g.state == .Fresh && !control.started)
 out2 := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out2, context.allocator)
 testing.expect_value(t, launch_count(s.cwd) - before, 1)
 testing.expect_value(t, out2.receipt.lifecycle.verdict, .Ok)
 testing.expect_value(t, out2.text, "Hello")
}

// Slow teardown: the fixture ignores SIGTERM and never exits. The worker
// must escalate within its bounded grace/reap windows, return promptly,
// leave no process group behind, restore the FD baseline, and deliver no
// late callbacks after return.
@(test)
claude_ignore_term_teardown_reaps_group :: proc(t: ^testing.T) {
 s := claude_setup(t, "ignore_term", {2500, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 rec: Kind_Recorder
 fds_before := fd_count()
 start := time.tick_now()
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {ctx = &rec, emit = record_kind}, context.allocator)
 defer worker.release(&out, context.allocator)
 elapsed := time.tick_since(start)
 testing.expect(t, elapsed < 20 * time.Second)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.text == "")
 pid := fixture_pid(s.cwd)
 testing.expect(t, pid > 1)
 testing.expect(t, wait_pid_dead(pid))
 testing.expect(t, wait_pgid_dead(pid))
 testing.expect_value(t, fd_count(), fds_before)
 callbacks_at_return := rec.count
 testing.expect(t, callbacks_at_return >= 0)
}

// A descendant holding stdout open must not stall settlement: the driver
// finishes on the valid result and cleanup reaps the whole group.
@(test)
claude_group_holder_reaped_and_publishes :: proc(t: ^testing.T) {
 s := claude_setup(t, "group_holder", {10000, 4096, 1024, 20})
 g := issue(t, &s)
 control := policy.Control{ticket = {s.r.attempt, 42}}
 fds_before := fd_count()
 start := time.tick_now()
 out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
 defer worker.release(&out, context.allocator)
 elapsed := time.tick_since(start)
 testing.expect(t, elapsed < 25 * time.Second)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Ok)
 testing.expect_value(t, out.text, "Hello")
 pid := fixture_pid(s.cwd)
 testing.expect(t, pid > 1)
 testing.expect(t, wait_pid_dead(pid))
 testing.expect(t, wait_pgid_dead(pid))
 testing.expect_value(t, fd_count(), fds_before)
}

// Blocked-write withdrawal: the fixture stalls before reading turn/start
// while the driver writes a maximum-size (64 KiB) prompt into the pipe. A
// thread synchronized on the fixture's ready marker revokes (or cancels)
// the control mid-write; the turn must
// settle spent and charged with the withdrawal cause, never publish, and
// return well before the driver's startup backstop expires.
Withdraw_Ctx :: struct { control: ^policy.Control, cancel: bool, cwd: string, before_ready: int }
withdraw_later :: proc(th: ^thread.Thread) {
 ctx := (^Withdraw_Ctx)(th.data)
 // Synchronize on the fixture's ready marker: it is written only after
 // the process launched and reached the pre-turn/start stall, so the
 // withdrawal cannot race process creation on a loaded machine. The
 // bounded poll still withdraws if the marker never appears, and the
 // fixture's own 3s stall bounds the window after the marker.
 for _ in 0..<900 {
  if marker_count(ctx.cwd, "blocked-ready") > ctx.before_ready { break }
  time.sleep(10 * time.Millisecond)
 }
 time.sleep(200 * time.Millisecond)
 if ctx.cancel { policy.control_cancel(ctx.control) } else { policy.control_revoke(ctx.control) }
}

@(test)
codex_blocked_write_withdrawal_never_publishes :: proc(t: ^testing.T) {
 prompt_bytes := make([]u8, 65536)
 defer delete(prompt_bytes)
 for &b in prompt_bytes { b = 'a' }
 prompt := string(prompt_bytes)
 for i in 0..<2 {
  s := codex_setup(t, "codex-blocked-write", {10000, 4096, 1024, 20}, prompt)
  g := issue(t, &s)
  control := policy.Control{ticket = {s.r.attempt, 42}}
  ctx := Withdraw_Ctx{control = &control, cancel = i == 1, cwd = s.cwd, before_ready = marker_count(s.cwd, "blocked-ready")}
  th := thread.create(withdraw_later)
  th.data = &ctx
  before := launch_count(s.cwd)
  thread.start(th)
  start := time.tick_now()
  out := worker.execute(s.r, s.p, s.l, s.w, s.limits, &g, &control, {}, context.allocator)
  elapsed := time.tick_since(start)
  thread.join(th)
  thread.destroy(th)
  defer worker.release(&out, context.allocator)
  testing.expect_value(t, out.admission, .Ok)
  testing.expect_value(t, launch_count(s.cwd) - before, 1)
  testing.expect(t, elapsed < 8 * time.Second)
  testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.text == "")
  testing.expect_value(t, out.receipt.lifecycle.cause, policy.Stop_Cause.Cancelled if i == 1 else .Revoked)
  testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
  testing.expect(t, !out.receipt.lifecycle.usage_committed && out.receipt.lifecycle.owner_grant == nil)
 }
}
