#+test
package local

import "core:testing"
import fp ".."
import fr "../../flowrun"

@(private = "file")
SOURCE :: `{"format":"noko-plan-1","id":"wf","entryStepId":"s","nodes":[{"id":"a","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"a"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["left","q\"uote","back\\slash"],"concurrency":2,"window":true}}}]}`

@(private = "file")
EMPTY :: `{"format":"noko-plan-1","id":"wf","entryStepId":"s","nodes":[{"id":"a","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"a"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":[],"concurrency":1,"window":true}}}]}`

@(private = "file")
tick :: proc(ctx: rawptr) -> u64 {return 0}

@(test)
table_is_paired_checked_and_released :: proc(t: ^testing.T) {
	p, d := fp.compile_checked(transmute([]u8)string(SOURCE), nil, context.allocator)
	if !testing.expect_value(t, d.code, fp.Code.None) {return}
	defer fp.release(&p)
	v, code := make_view(&p, context.allocator, true)
	if !testing.expect_value(t, code, fp.Code.None) {return}
	defer release_view(&v)
	table, tcode := make_window_table(&p, &v, context.allocator)
	if !testing.expect_value(t, tcode, fp.Code.None) {return}
	defer release_window_table(&table)
	testing.expect(t, window_paired(&table, &v), "paired")
	row, found := window_source(&table, 0)
	testing.expect(t, found && row.n == 3 && row.c == 2 && row.worker == 1 && row.join == 2, "row")
	_, other := window_source(&table, 1)
	testing.expect_value(t, other, false)
	text, ok := window_text(&table, 0, 1)
	testing.expect(t, ok && text == `q"uote`, "operand copy")
	_, past := window_text(&table, 0, 3)
	testing.expect_value(t, past, false)
	set := window_set(&table)
	testing.expect(t, set.rows[0].present && len(set.items) == 3, "flowrun set")
	// A view without the opt in refuses the tagged source.
	_, closed := make_view(&p, context.allocator)
	testing.expect_value(t, closed, fp.Code.Internal)
	// A different view is never paired.
	other_view := View{plan = v.plan}
	other_view.plan = nil
	testing.expect_value(t, window_paired(&table, &other_view), false)
	release_window_table(&table)
	testing.expect_value(t, window_paired(&table, &v), false)
	release_window_table(&table)
}

@(test)
execute_windows_joins_in_input_order_and_execute_stays_closed :: proc(t: ^testing.T) {
	p, d := fp.compile_checked(transmute([]u8)string(SOURCE), nil, context.allocator)
	if !testing.expect_value(t, d.code, fp.Code.None) {return}
	defer fp.release(&p)
	caps := fp.Capabilities{roles = {.Compute}}
	cfg := fr.Run_Config{run_id = 3, max_steps = 256, deadline_ms = 1000}
	res, diag := execute_windows(&p, caps, cfg, Driver{now_ms = tick}, nil, context.allocator)
	defer fr.run_result_release(&res)
	testing.expect_value(t, diag.code, fp.Code.None)
	testing.expect_value(t, res.code, fr.Code.None)
	testing.expect_value(t, res.used, u32(5))
	testing.expect_value(t, string(fr.result_bytes(&res)), `["left","q\"uote","back\\slash"]`)
	closed, cdiag := execute(&p, caps, cfg, Driver{now_ms = tick}, nil, context.allocator)
	defer fr.run_result_release(&closed)
	testing.expect_value(t, cdiag.code, fp.Code.Internal)
	testing.expect_value(t, len(fr.result_bytes(&closed)), 0)
}

@(test)
execute_windows_empty_and_short_budget :: proc(t: ^testing.T) {
	p, d := fp.compile_checked(transmute([]u8)string(EMPTY), nil, context.allocator)
	if !testing.expect_value(t, d.code, fp.Code.None) {return}
	defer fp.release(&p)
	caps := fp.Capabilities{roles = {.Compute}}
	cfg := fr.Run_Config{run_id = 3, max_steps = 256, deadline_ms = 1000}
	res, diag := execute_windows(&p, caps, cfg, Driver{now_ms = tick}, nil, context.allocator)
	defer fr.run_result_release(&res)
	testing.expect_value(t, diag.code, fp.Code.None)
	testing.expect_value(t, string(fr.result_bytes(&res)), "[]")
	testing.expect_value(t, res.used, u32(2))
	cfg.max_steps = 1
	short, sdiag := execute_windows(&p, caps, cfg, Driver{now_ms = tick}, nil, context.allocator)
	defer fr.run_result_release(&short)
	testing.expect_value(t, sdiag.code, fp.Code.None)
	testing.expect_value(t, short.code, fr.Code.Step_Limit)
	testing.expect_value(t, short.used, u32(0))
}
