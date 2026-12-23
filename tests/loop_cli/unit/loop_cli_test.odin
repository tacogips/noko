package loop_cli_test

// The production dispatch boundary over a scripted source. The source counts
// every call so refusals before effects and single close are observable.

import "core:mem"
import "core:strings"
import "core:testing"
import lc "../../../odin/loopcli"

ZERO_DEF :: "0700000000000000000000000000000000000000000000000000000000000000"
RUN_ARG :: "10:1:" + ZERO_DEF

Fault :: enum u8 {None, Open, Load, Identity, Revision, Confirm, Close}

Fake :: struct {
	fault:                        Fault,
	kind:                         int,
	opens, loads, confirms, closes: int,
}

fake_open :: proc(ctx: rawptr, root: string) -> bool {
	f := (^Fake)(ctx)
	f.opens += 1
	return f.fault != .Open
}

fake_load :: proc(ctx: rawptr, grant: lc.Grant, out: ^lc.Facts) -> bool {
	f := (^Fake)(ctx)
	f.loads += 1
	if f.fault == .Load { return false }
	out.run_id, out.revision, out.definition = grant.id, grant.revision, grant.definition
	out.contract = {definition = grant.definition, steps = {1, 2, 3, 4}}
	out.rows[0] = {.Verify, 1, 1, .Success, .Passed}
	out.rows[1] = {.Review, 2, 2, .Success, .Passed}
	out.n = 2
	out.status = .Incomplete
	switch f.kind {
	case 1:
		out.rows[2] = {.Accept, 4, 3, .Success, .Accepted}
		out.n = 3
		out.status, out.accepted = .Succeeded, true
	case 2:
		out.rows[1].verdict = .Rejected
	}
	if f.fault == .Identity { out.run_id += 1 }
	if f.fault == .Revision { out.revision += 1 }
	return true
}

fake_confirm :: proc(ctx: rawptr) -> bool {
	f := (^Fake)(ctx)
	f.confirms += 1
	return f.fault != .Confirm
}

fake_close :: proc(ctx: rawptr) -> bool {
	f := (^Fake)(ctx)
	f.closes += 1
	return f.fault != .Close
}

source_of :: proc(f: ^Fake) -> lc.Source {
	return {ctx = f, open = fake_open, load = fake_load, confirm = fake_confirm, close = fake_close}
}

root_ok :: proc(root: string) -> bool {
	return len(root) > 1 && root[0] == '/'
}

run_id :: proc(text: string) -> (value: u64, ok: bool) {
	if len(text) == 0 || (len(text) > 1 && text[0] == '0') { return 0, false }
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' { return 0, false }
		value = value * 10 + u64(text[i] - '0')
	}
	return value, true
}

CHECKS := lc.Host_Checks{root_ok = root_ok, run_id = run_id}

call :: proc(f: ^Fake, args: []string, out: []u8, allocator := context.allocator) -> lc.Outcome {
	return lc.dispatch(args, CHECKS, source_of(f), out, allocator)
}

@(test)
invalid_shapes_open_nothing :: proc(t: ^testing.T) {
	cases := [][]string{
		{},
		{"start"},
		{"status"},
		{"status", "10"},
		{"status", "10", "--root", "/s"},
		{"status", "10", "--run", RUN_ARG},
		{"status", "11", "--root", "/s", "--run", RUN_ARG},
		{"status", "10", "--root", "/", "--run", RUN_ARG},
		{"status", "10", "--root", "s", "--run", RUN_ARG},
		{"status", "10", "--root", "/s", "--root", "/s", "--run", RUN_ARG},
		{"status", "10", "--root", "/s", "--run", RUN_ARG, "--gate", "review"},
		{"status", "10", "--root", "/s", "--run", RUN_ARG, "--check"},
		{"status", "10", "--root", "/s", "--run", RUN_ARG, "--output", "table"},
		{"status", "10", "--root", "/s", "--run", RUN_ARG, "--help"},
		{"status", "10", "extra", "--root", "/s", "--run", RUN_ARG},
		{"evidence", "10", "--root", "/s", "--run", RUN_ARG, "--limit", "1"},
		{"gates", "10", "--root", "/s", "--run", RUN_ARG, "--gate", "verify"},
		{"gates", "10", "--root", "/s", "--run", RUN_ARG, "--check=true"},
		{"gates", "10", "--root", "/s", "--run", RUN_ARG, "--gate"},
		{"gates", "10", "--root", "/s", "--run", RUN_ARG, "--gate="},
		{"list", "--root", "/s", "--run", RUN_ARG, "--limit", "0"},
		{"list", "--root", "/s", "--run", RUN_ARG, "--limit", "51"},
		{"list", "--root", "/s", "--run", RUN_ARG, "--limit", "01"},
		{"list", "--root", "/s", "--run", RUN_ARG, "--limit", "99999999999999999999999"},
		{"list", "--root", "/s", "--run", RUN_ARG, "--status", "done"},
		{"list", "--root", "/s", "--run", RUN_ARG, "--gate-decision", "needs_work"},
		{"list", "--root", "/s", "--run", RUN_ARG, "--output", "yaml"},
		{"list", ZERO_DEF, "--workflow", ZERO_DEF, "--root", "/s", "--run", RUN_ARG},
		{"list", "--root", "/s", "--run", RUN_ARG, "--run", "10:2:" + ZERO_DEF},
		{"history", "--root", "/s", "--run", "0:1:" + ZERO_DEF},
		{"history", "--root", "/s", "--run", "10:0:" + ZERO_DEF},
		{"history", "--root", "/s", "--run", "10:4097:" + ZERO_DEF},
		{"history", "--root", "/s", "--run", "10:1:00"},
		{"history", "--root", "/s", "--run", RUN_ARG + ":x"},
		{"history", "--root", "/s", "--run", "1:1:" + ZERO_DEF, "--run", "2:1:" + ZERO_DEF, "--run", "3:1:" + ZERO_DEF,
			"--run", "4:1:" + ZERO_DEF, "--run", "5:1:" + ZERO_DEF, "--run", "6:1:" + ZERO_DEF,
			"--run", "7:1:" + ZERO_DEF, "--run", "8:1:" + ZERO_DEF, "--run", "9:1:" + ZERO_DEF},
		{"stats", "--root", "/s", "--run", RUN_ARG, "--output", "json"},
		{"stats", "--root", "/s", "--run", RUN_ARG, "--status", "failed"},
		{"stats", "--root", "/s", "--run", RUN_ARG, "--workflow", ZERO_DEF},
	}
	out: [4096]u8
	fake: Fake
	for args in cases {
		o := call(&fake, args, out[:])
		testing.expectf(t, o.code == 2 && o.n == 0 && o.diag == lc.DIAG_USAGE, "accepted %v", args)
	}
	testing.expect_value(t, fake.opens, 0)
	o := call(&fake, {"status", "10", "--root=/s", "--run=" + RUN_ARG}, out[:])
	testing.expect_value(t, o.code, 0)
	testing.expect_value(t, fake.opens, 1)
}

@(test)
help_opens_nothing :: proc(t: ^testing.T) {
	out: [4096]u8
	fake: Fake
	for verb in ([]string{"status", "evidence", "gates", "list", "history", "stats"}) {
		for flag in ([]string{"-h", "--help"}) {
			o := call(&fake, {verb, flag}, out[:])
			testing.expect(t, o.code == 0 && o.n > 0)
			testing.expect(t, strings.contains(string(out[:o.n]), verb))
		}
	}
	o := call(&fake, {"--help"}, out[:])
	testing.expect_value(t, string(out[:o.n]), lc.FAMILY_HELP)
	testing.expect_value(t, fake.opens, 0)
	testing.expect(t, lc.routed({"stats"}) && lc.routed({"-h"}))
	testing.expect(t, !lc.routed({"start"}) && !lc.routed({"-h", "x"}) && !lc.routed({}))
}

@(test)
publishes_after_confirm_and_close :: proc(t: ^testing.T) {
	out: [4096]u8
	fake := Fake{kind = 1}
	o := call(&fake, {"stats", "--root", "/s", "--run", RUN_ARG}, out[:])
	testing.expect_value(t, o.code, 0)
	testing.expect_value(t, string(out[:o.n]), "{\"gates\":2,\"sessions\":1}\n")
	testing.expect_value(t, fake.loads, 1)
	testing.expect_value(t, fake.confirms, 1)
	testing.expect_value(t, fake.closes, 1)
}

@(test)
late_failures_publish_nothing :: proc(t: ^testing.T) {
	args := []string{"status", "10", "--root", "/s", "--run", RUN_ARG}
	for fault in Fault {
		if fault == .None { continue }
		out: [4096]u8
		fake := Fake{fault = fault}
		o := call(&fake, args, out[:])
		testing.expectf(t, o.code == 1 && o.n == 0 && o.diag == lc.DIAG_READ, "%v published", fault)
		testing.expectf(t, out == {}, "%v left bytes", fault)
		testing.expectf(t, fake.closes == (0 if fault == .Open else 1), "%v close count %d", fault, fake.closes)
	}
	// A full buffer refuses the whole answer.
	small: [16]u8
	fake: Fake
	o := call(&fake, args, small[:])
	testing.expect(t, o.code == 1 && o.n == 0 && small == {})
	testing.expect_value(t, fake.closes, 1)
}

// Fails every allocation once the budget is spent.
Budget :: struct {
	left:    int,
	backing: mem.Allocator,
}

budget_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	b := (^Budget)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		if b.left == 0 { return nil, .Out_Of_Memory }
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
	for left in 0 ..< 2 {
		budget := Budget{left = left, backing = context.allocator}
		out: [4096]u8
		fake: Fake
		o := call(&fake, {"status", "10", "--root", "/s", "--run", RUN_ARG}, out[:], {budget_proc, &budget})
		testing.expect(t, o.code == 1 && o.n == 0)
		testing.expect_value(t, fake.opens, 0)
	}
}

@(test)
gate_check_precedence :: proc(t: ^testing.T) {
	Row :: struct {
		kind:     int,
		selector: string,
		code:     int,
	}
	rows := []Row{
		{0, "", 1}, {0, "review", 0}, {0, "accept", 1},
		{1, "", 0}, {1, "review", 0}, {1, "accept", 0},
		{2, "", 3}, {2, "review", 3}, {2, "accept", 1},
	}
	for row in rows {
		out: [4096]u8
		fake := Fake{kind = row.kind}
		args := make([dynamic]string, context.allocator)
		defer delete(args)
		append(&args, "gates", "10", "--root", "/s", "--run", RUN_ARG, "--check")
		if row.selector != "" { append(&args, "--gate", row.selector) }
		o := call(&fake, args[:], out[:])
		testing.expectf(t, o.code == row.code && o.n > 0, "kind %d %q gave %d", row.kind, row.selector, o.code)
		testing.expect_value(t, o.diag, lc.DIAG_PENDING if row.code == 1 else "")
	}
}
