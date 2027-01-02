package replay

import "core:mem"
import "core:testing"
import aicli "../../../odin/aicli"
import adapter "../../../odin/adapter"
import agent "../../../vendor/miko/agent"

Publication_Probe :: struct {
 present: bool,
 fail_err: bool,
 calls: int,
 order: [3]aicli.Stream,
 usage: [514]u8,
 usage_len: int,
}

publication_arm :: proc(ctx: rawptr) -> bool { return true }
publication_disarm :: proc(ctx: rawptr) {}
publication_now :: proc(ctx: rawptr) -> u64 { return 0 }
publication_write :: proc(ctx: rawptr, stream: aicli.Stream, data: string) -> bool {
 p := (^Publication_Probe)(ctx)
 if p.calls < len(p.order) { p.order[p.calls] = stream }
 p.calls += 1
 if stream == .Err {
  p.usage_len = min(len(data), len(p.usage))
  copy(p.usage[:p.usage_len], data)
 }
 return !(stream == .Err && p.fail_err)
}
publication_run :: proc(ctx: rawptr, step: adapter.Step, auth: ^adapter.Authorization, launch: adapter.Launch, limits: adapter.Limits, cancel: agent.Cancel, a: mem.Allocator) -> adapter.Step_Outcome {
 p := (^Publication_Probe)(ctx)
 answer := make([]u8, 2, a)
 copy(answer, "ok")
 outcome := adapter.Step_Outcome{turn_completed = true, stop = .Completed, evidence = adapter.ALL_EVIDENCE, result_text = string(answer)}
 if p.present { outcome.usage = agent.Usage{present = {.Input}, input_tokens = 0} }
 return outcome
}

@(test)
production_publication_order_and_zero_presence :: proc(t: ^testing.T) {
 for present in ([2]bool{false, true}) {
  p := Publication_Probe{present = present}
  host := aicli.Host{ctx = &p, arm = publication_arm, disarm = publication_disarm, now_ms = publication_now, write = publication_write, run = publication_run}
  args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "--usage", "--", "prompt"}
  code := aicli.execute(args, host, context.allocator)
  testing.expectf(t, code == 0, "exit mismatch: got %d", code)
  testing.expectf(t, p.calls >= 2 && p.order[0] == .Err && p.order[1] == .Out, "publication order mismatch: calls=%d order=%v", p.calls, p.order)
  expected := "noko: claude usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?\n"
  if present { expected = "noko: claude usage serial=1 input=0 output=? cached=? total=? reasoning=? window=? cost_usd=?\n" }
  testing.expectf(t, string(p.usage[:p.usage_len]) == expected, "input presence mismatch: got %q expected %q", string(p.usage[:p.usage_len]), expected)
 }
}

@(test)
failed_usage_write_still_attempts_answer_once :: proc(t: ^testing.T) {
 p := Publication_Probe{present = true, fail_err = true}
 host := aicli.Host{ctx = &p, arm = publication_arm, disarm = publication_disarm, now_ms = publication_now, write = publication_write, run = publication_run}
 args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "--usage", "--", "prompt"}
 code := aicli.execute(args, host, context.allocator)
 testing.expect_value(t, code, 0)
 testing.expectf(t, p.calls == 3 && p.order[0] == .Err && p.order[1] == .Out && p.order[2] == .Out, "writes mismatch: calls=%d order=%v", p.calls, p.order)
}

Reentry_Probe :: struct {
 machine: ^aicli.Machine,
 calls: int,
}

reentry_write :: proc(ctx: rawptr, stream: aicli.Stream, data: string) -> bool {
 p := (^Reentry_Probe)(ctx)
 p.calls += 1
 if p.calls == 1 {
  host := aicli.Host{ctx = ctx, write = reentry_write}
  _ = aicli.answer_report(host, p.machine, .Claude_Code, adapter.Step_Outcome{result_text = "duplicate"})
 }
 return true
}

@(test)
reentrant_answer_consumes_authorization_before_write :: proc(t: ^testing.T) {
 m := aicli.Machine{phase = .Report, stdout = .Result, stop = .Completed}
 p := Reentry_Probe{machine = &m}
 host := aicli.Host{ctx = &p, write = reentry_write}
 _ = aicli.answer_report(host, &m, .Claude_Code, adapter.Step_Outcome{result_text = "ok"})
 testing.expect_value(t, p.calls, 2)
 testing.expect_value(t, m.phase, aicli.Phase.Done)
}
