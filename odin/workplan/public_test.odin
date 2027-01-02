#+test
package workplan

import wb "../workboard"
import "core:testing"

@(private = "file")
stamp :: proc(n: u8) -> wb.Stamp {
	return {i64(n), {wb.public_make(u64(n), {9 = 0}), wb.public_make(u64(n), {9 = 1})}}
}

@(test)
public_requests_resolve_owner_reply_and_single_promotion :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	reg: wb.Registry
	defer wb.registry_release(&reg)

	refused := public_run(&s, &reg, {action = .Create, kind = .Task, text = "x", topic = "demo", has_topic = true}, false, stamp(1))
	testing.expect(t, refused.why == .Not_Found && s.version == 0)
	made := public_run(&s, &reg, {action = .Create, kind = .Task, text = "one", topic = "topic:demo", has_topic = true}, true, stamp(1))
	testing.expect(t, made.why == .None && made.task == 2 && len(reg.items) == 2)
	other := public_run(&s, &reg, {action = .Create, kind = .Task, text = "two", topic = "demo", has_topic = true}, true, stamp(2))
	testing.expect(t, other.why == .None && other.task == 3)

	first, second := reg.items[1].public, reg.items[2].public
	one, two := wb.public_text(&first), wb.public_text(&second)
	said := public_run(&s, &reg, {action = .Comment, id = one, text = "child"}, false, stamp(3))
	testing.expect(t, said.why == .None && said.comment == 1)
	note := reg.comments[0].public
	comment := wb.public_text(&note)
	wrong := public_run(&s, &reg, {action = .Comment, id = two, text = "no", reply = comment, has_reply = true}, false, stamp(4))
	testing.expect_value(t, wrong.why, Public_Refusal.Reply_Unrelated)
	child := public_run(&s, &reg, {action = .Promote, id = comment}, false, stamp(5))
	testing.expect(t, child.why == .None && child.task == 4 && s.tasks[3].locations[0].parent == 2)
	version := s.version
	again := public_run(&s, &reg, {action = .Promote, id = comment}, false, stamp(6))
	testing.expect(t, again.why == .Already_Promoted && s.version == version)

	status := public_run(&s, &reg, {action = .Status, id = one, status = wb.Status.Todo, expected = 0}, false, stamp(7))
	testing.expect(t, status.why == .None && reg.items[1].updated == 7 && reg.items[1].created == 1)
	missing := public_run(&s, &reg, {action = .Move, id = "malformed", root = true}, false, stamp(8))
	testing.expect_value(t, PUBLIC_MESSAGES[missing.why], "item not found")
}
