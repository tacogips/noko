#+build darwin
package integration

import "core:strings"
import "core:mem"
import "core:testing"
import "core:sys/posix"
import policy "../.."
import worker ".."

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
