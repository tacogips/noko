package main

// External importing caller for codexturn.run (check.py). Exercises the
// public Hooks surface outside the package: progress sink order/rejection,
// Revoked > Cancelled > Timeout sampling priority with a fake clock, and
// the RC3 redacted handover through run (previous_attempt=N).
// Usage: hooktest <fake> <ws> <scenario>
// Prints SINK lines and one RESULT line; check.py asserts exact codes.

import "core:fmt"
import "core:os"
import "core:strings"
import codexturn "../.."

Ctx :: struct {
	revoked:    bool,
	cancelled:  bool,
	reject:     bool,
	flip_on_sink: bool,
	clock_jump_at: int, // 0 = never; else calls >= this return past budget
	calls:      int,
	sink_count: int,
}

h_revoked :: proc(ctx: rawptr) -> bool {
	return (^Ctx)(ctx).revoked
}

h_cancelled :: proc(ctx: rawptr) -> bool {
	return (^Ctx)(ctx).cancelled
}

h_now :: proc(ctx: rawptr) -> u64 {
	c := (^Ctx)(ctx)
	c.calls += 1
	if c.clock_jump_at > 0 && c.calls >= c.clock_jump_at {
		return 1000 + 999_999
	}
	return 1000 + u64(max(0, c.calls - 1))
}

h_sink :: proc(ctx: rawptr, record: codexturn.worker_progress) -> bool {
	c := (^Ctx)(ctx)
	c.sink_count += 1
	fmt.printf("SINK ordinal=%d kind=%d bytes=%d\n", record.ordinal, int(record.kind), record.bytes)
	if c.flip_on_sink {
		c.revoked = true
		c.cancelled = true
	}
	if c.reject {
		return false
	}
	return true
}

main :: proc() {
	if len(os.args) != 4 {
		fmt.println("usage: hooktest <fake> <ws> <scenario>")
		os.exit(2)
	}
	fake := os.args[1]
	ws := os.args[2]
	scenario := os.args[3]
	home := strings.concatenate({ws, "/home"}, context.temp_allocator)
	chome := strings.concatenate({ws, "/chome"}, context.temp_allocator)

	ctx := Ctx{}
	prompt := "hello"
	has_prior := false
	prior_serial: u64
	switch scenario {
	case "normal":
	case "sinkreject":
		ctx.reject = true
	case "revoked":
		ctx.revoked = true
		ctx.cancelled = true
	case "cancelled":
		ctx.cancelled = true
	case "revoked_after":
		ctx.flip_on_sink = true
	case "timeoutclock":
		ctx.clock_jump_at = 2
	case "cancel_vs_timeout":
		ctx.cancelled = true
		ctx.clock_jump_at = 3
	case "handover":
		has_prior = true
		prior_serial = 7
	case "handover_over":
		has_prior = true
		prior_serial = 7
		buf := make([]u8, 65530, context.temp_allocator)
		for &b in buf {
			b = 'a'
		}
		prompt = string(buf)
	case:
		fmt.println("unknown scenario")
		os.exit(2)
	}

	profile := codexturn.Profile{
		executable         = fake,
		cwd                = ws,
		home               = home,
		codex_home         = chome,
		model              = "gpt-test-1",
		consent            = true,
		restricted_profile = true,
	}
	input := codexturn.Input{
		ticket       = codexturn.ai_ticket(),
		prompt       = prompt,
		prior_serial = prior_serial,
		has_prior    = has_prior,
		mode         = .Text,
		result_cap   = codexturn.MAX_RESULT_BYTES_AI,
		remaining_ms = 5000,
	}
	hooks := codexturn.Hooks{
		ctx       = &ctx,
		cancelled = h_cancelled,
		revoked   = h_revoked,
		now_ms    = h_now,
		sink      = h_sink,
		sink_ctx  = &ctx,
	}
	res := codexturn.run(profile, input, hooks, context.allocator)
	defer codexturn.release(&res)
	fmt.printf("RESULT code=%s cause=%d primary=%d close=%d charged=%v unresolved=%v published=%v usage_present=%v text=%q sink=%d\n",
		codexturn.code_text(res.code), int(res.receipt.cause), int(res.receipt.primary), int(res.receipt.close), res.receipt.charged,
		res.receipt.unresolved, res.receipt.published, res.usage_present, res.text,
		ctx.sink_count)
}
