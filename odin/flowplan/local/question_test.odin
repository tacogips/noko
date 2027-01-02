#+test
package local

import "core:testing"
import fp ".."
import fr "../../flowrun"

@(private = "file")
TYPED :: `{"format":"noko-plan-1","id":"wait","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,
"question":{"id":"publish","item":1,"prompt":"Publish result?","response":"boolean","required":true}}}}]}`

@(private = "file")
CAPS :: proc() -> fp.Capabilities {return {roles = {.Compute, .Assistant}, agent = true}}

@(test)
typed_question_lowers_into_the_durable_view :: proc(t: ^testing.T) {
	plan, d := fp.compile(transmute([]u8)string(TYPED), nil, context.allocator)
	defer fp.release(&plan)
	testing.expect_value(t, d.code, fp.Code.None)
	owner, code := open_owner(&plan, CAPS(), context.allocator)
	defer release_owner(&owner)
	testing.expect_value(t, code, fp.Code.None)
	view := owner_plan(&owner)
	if view == nil {testing.fail(t); return}
	q, _ := fp.question(&plan)
	item, prompt, found := fr.plan_question(view, u32(q.source))
	testing.expect(t, found && item == 1 && prompt == "Publish result?")
	testing.expect(t, fr.plan_question_applies(view, u32(q.source), u32(q.worker), 1, 1))
	testing.expect(t, !fr.plan_question_applies(view, u32(q.source), u32(q.worker), 1, 0))
}

@(private = "file")
now :: proc(_: rawptr) -> u64 {return 1}

@(test)
standalone_execution_refuses_a_typed_question_before_any_start :: proc(t: ^testing.T) {
	plan, d := fp.compile(transmute([]u8)string(TYPED), nil, context.allocator)
	defer fp.release(&plan)
	testing.expect_value(t, d.code, fp.Code.None)
	starts := 0
	driver := Driver {
		ctx = &starts,
		start = proc(ctx: rawptr, _: ^Slot) -> bool {(^int)(ctx)^ += 1; return false},
		join = proc(_: rawptr, _: ^Slot) {},
		now_ms = now,
	}
	grant := fr.Grant{executable = "/synthetic/agent", working_dir = "/synthetic", home = "/synthetic"}
	cfg := fr.Run_Config{run_id = 1, max_steps = 8, deadline_ms = 1000, grant = &grant}
	_, refused := execute(&plan, CAPS(), cfg, driver, nil, context.allocator)
	testing.expect_value(t, refused.code, fp.Code.Unsupported)
	_, windows := execute_windows(&plan, CAPS(), cfg, driver, nil, context.allocator)
	testing.expect_value(t, windows.code, fp.Code.Unsupported)
	owner, code := open_owner(&plan, CAPS(), context.allocator)
	defer release_owner(&owner)
	testing.expect_value(t, code, fp.Code.None)
	res := fr.run(owner_plan(&owner), cfg, {ctx = &starts, now_ms = now}, context.allocator)
	defer fr.run_result_release(&res)
	testing.expect_value(t, res.code, fr.Code.Invalid_Plan)
	testing.expect_value(t, starts, 0)
}
