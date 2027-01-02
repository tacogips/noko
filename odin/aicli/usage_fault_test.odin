#+test
package aicli

import "core:testing"
import agent "../../vendor/miko/agent"
import "../adapter"
import "../agentusage"

@(private = "file")
USAGE_ARGS := []string{"ai", "run", "--usage", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "hello"}

@(test)
test_usage_execute_rejects_unverified_and_cancelled :: proc(t: ^testing.T) {
	for scenario in 0..<5 {
		p := new_probe()
		// A leaked line would show this nonzero input, so its absence is meaningful.
		p.outcome.usage = agent.Usage{present = {.Input}, input_tokens = 9}
		switch scenario {
		case 0: p.cancel_on_run = true
		case 1: p.outcome.evidence = {}
		case 2: p.outcome.cleanup_failed = true
		case 3: p.outcome.usage = agent.Usage{present = {.Cost_USD}, cost_usd = -1}
		case 4:
			// A provider error that carries a usage sample must not publish it.
			p.outcome.stop = .Absent
			p.outcome.turn_completed = false
			p.outcome.unknown_outcome = true
		}
		code := execute(USAGE_ARGS, host_of(&p), context.allocator)
		testing.expect(t, code != 0)
		testing.expect_value(t, out_of(&p), "")
		testing.expect(t, !contains(err_of(&p), "usage serial="))
		testing.expect_value(t, p.runs, 1)
		testing.expect_value(t, p.disarms, 1)
	}
}

@(test)
test_usage_execute_commit_and_stdout_failure :: proc(t: ^testing.T) {
	p := new_probe()
	p.outcome.usage = agent.Usage{present = {.Input}, input_tokens = 9}
	testing.expect_value(t, execute(USAGE_ARGS, host_of(&p), context.allocator), 0)
	testing.expect_value(t, out_of(&p), "answer\n")
	testing.expect(t, contains(err_of(&p), "usage serial=1 input=9"))
	testing.expect_value(t, p.err_writes, 1)

	q := new_probe()
	q.fail_stdout = true
	testing.expect_value(t, execute(USAGE_ARGS, host_of(&q), context.allocator), 1)
	testing.expect_value(t, out_of(&q), "")
	testing.expect(t, contains(err_of(&q), "writing the result failed"))
}

@(test)
test_usage_zero_is_distinct_from_unknown :: proc(t: ^testing.T) {
 routes := [2]adapter.Route{.Claude_Code, .Codex}
 for route in routes {
  m := Machine{phase = .Running, launches = 1}
  ledger: agentusage.Ledger
  buf: [514]u8
  outcome := adapter.Step_Outcome{turn_completed = true, stop = .Completed, evidence = adapter.ALL_EVIDENCE, result_text = "ok"}
  outcome.usage = agent.Usage{present = {.Input, .Cost_USD}, input_tokens = 0, cost_usd = 0}
  line := settle(&m, &ledger, route, true, outcome, false, buf[:])
  testing.expect(t, contains(line, "input=0 output=?"))
  testing.expect(t, contains(line, "cost_usd=0.000000000"))
  testing.expect_value(t, m.stop, Stop.Completed)
 }
}

@(test)
test_usage_line_requires_opt_in_and_keeps_missing_unknown :: proc(t: ^testing.T) {
 plain := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "hello"}
 p := new_probe()
 p.outcome.usage = agent.Usage{present = {.Input}, input_tokens = 9}
 testing.expect_value(t, execute(plain, host_of(&p), context.allocator), 0)
 testing.expect_value(t, out_of(&p), "answer\n")
 testing.expect_value(t, err_of(&p), "")
 testing.expect_value(t, p.err_writes, 0)

 q := new_probe()
 testing.expect_value(t, execute(USAGE_ARGS, host_of(&q), context.allocator), 0)
 testing.expect_value(t, err_of(&q), "noko: claude usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?\n")
 testing.expect_value(t, q.err_writes, 1)
}

@(test)
test_usage_out_of_range_cost_is_rejected :: proc(t: ^testing.T) {
 p := new_probe()
 p.outcome.usage = agent.Usage{present = {.Input, .Cost_USD}, input_tokens = 9, cost_usd = 20000000000.0}
 testing.expect(t, execute(USAGE_ARGS, host_of(&p), context.allocator) != 0)
 testing.expect_value(t, out_of(&p), "")
 testing.expect(t, !contains(err_of(&p), "usage serial="))
 testing.expect_value(t, p.runs, 1)
}

@(private = "file")
Usage_Reentry :: struct {
 machine: ^Machine,
 buf: ^[514]u8,
 calls: int,
}

@(private = "file")
usage_reentry_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
 p := (^Usage_Reentry)(ctx)
 p.calls += 1
 if p.calls == 1 {
  host := Host{ctx = ctx, write = usage_reentry_write}
  usage_report(host, p.machine, data, p.buf[:])
 }
 return false
}

@(test)
test_usage_report_consumes_authorization_before_failed_write :: proc(t: ^testing.T) {
 m := Machine{phase = .Report}
 buf: [514]u8
 p := Usage_Reentry{machine = &m, buf = &buf}
 host := Host{ctx = &p, write = usage_reentry_write}
 usage_report(host, &m, "redacted\n", buf[:])
 usage_report(host, &m, "redacted\n", buf[:])
 testing.expect_value(t, p.calls, 1)
}
