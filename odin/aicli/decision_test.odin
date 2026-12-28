#+test
package aicli

import "core:c"
import "core:fmt"
import "core:testing"

@(private)
decision_unreachable_read :: proc(_: rawptr, _: []u8, _: u64) -> (int, Read_Status) {
 panic("invalid argv attempted to read stdin")
}

@(private)
decision_test_write :: proc(_: rawptr, _: Stream, _: string) -> bool { return true }

@(test)
test_decision_argv :: proc(t: ^testing.T) {
 host := Host{read_stdin = decision_unreachable_read, write = decision_test_write}
 testing.expect_value(t, execute({"ai", "decide", "--help"}, host, context.allocator), 0)
 for flag in ([5]string{"--", "--authorize-launch", "--prompt-stdin", "--credential-fd", "--help"}) {
  testing.expect_value(t, execute({"ai", "decide", "--authorize-decision", flag}, host, context.allocator), 2)
 }
 configuration := fmt.tprintf("%d", 19)
 base := "http://127.0.0.1:143/api"
 args := [?]string{
  "--authorize-decision", "--request-stdin", "--test-loopback", "--provider", "openrouter",
  "--grant-provider", "openrouter", "--model", configuration, "--grant-model", configuration,
  "--route", "decisions", "--grant-route", "decisions", "--endpoint", base, "--grant-endpoint", base,
  "--workspace-id", "7", "--generation", "18446744073709551615",
  "--grant-sha256", "0000000000000000000000000000000000000000000000000000000000000000",
 }
 targets: [2][80]u8
 request, status := parse_decision_args(args[:], &targets)
 testing.expect_value(t, status, Decision_Syntax.Execute)
 testing.expect_value(t, request.generation, max(u64))
 args[22] = "18446744073709551616"
 _, status = parse_decision_args(args[:], &targets)
 testing.expect_value(t, status, Decision_Syntax.Invalid)
}

@(private)
Decision_Output_Probe :: struct { calls, polls, waits: int, short, expired: bool }

@(private)
test_decision_live :: proc(ctx: rawptr) -> (u64, bool) {
 probe := (^Decision_Output_Probe)(ctx)
 probe.polls += 1
 return 10, !probe.expired
}

@(private)
test_decision_write :: proc(ctx: rawptr, data: string) -> (int, c.int) {
 probe := (^Decision_Output_Probe)(ctx)
 probe.calls += 1
 if probe.short { return len(data) - 1, 0 }
 switch probe.calls {
 case 1: return -1, EINTR
 case 2: return -1, EAGAIN
 case: return len(data), 0
 }
}

@(private)
test_decision_wait :: proc(ctx: rawptr, _: u64) -> bool {
 (^Decision_Output_Probe)(ctx).waits += 1
 return true
}

@(test)
test_decision_publication_never_retries_a_partial_record :: proc(t: ^testing.T) {
 probe := Decision_Output_Probe{short = true}
 record := "{}\n"
 testing.expect(t, !publish_decision_line(record, &probe, test_decision_live, test_decision_write, test_decision_wait))
 testing.expect_value(t, probe.calls, 1)
 probe = {}
 testing.expect(t, publish_decision_line(record, &probe, test_decision_live, test_decision_write, test_decision_wait))
 testing.expect_value(t, probe.calls, 3)
 testing.expect_value(t, probe.waits, 1)
 probe = {expired = true}
 testing.expect(t, !publish_decision_line(record, &probe, test_decision_live, test_decision_write, test_decision_wait))
 testing.expect_value(t, probe.calls, 0)
}
