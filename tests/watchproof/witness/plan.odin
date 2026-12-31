package witness

import "core:mem"
import fp "../../../odin/flowplan"
import local "../../../odin/flowplan/local"
import fr "../../../odin/flowrun"
import ph "../../../odin/planhost"

PLAN_HEAD :: `{"format":"noko-plan-1","id":"watch","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"begin"},{"id":"work","kind":"agent","agentSandbox":"read-only"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"work"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":[`

// Writes the fixture into caller storage. Every operand has a distinct value.
plan_source :: proc(buf: []u8, count, width: u32, window: bool) -> ([]u8, bool) {
	if width < 1 || width > 2 || count > (254 if window else 8) || (!window && count == 0) {
		return nil, false
	}
	tail := `}}}]}`
	if window {tail = `,"window":true}}}]}`}
	if len(buf) < len(PLAN_HEAD) + int(count) * 6 + len(`],"concurrency":2`) + len(tail) {
		return nil, false
	}
	n := copy(buf, PLAN_HEAD)
	for i in 0 ..< count {
		if i != 0 {
			buf[n] = ','
			n += 1
		}
		item := [5]u8{'"', '0' + u8(i / 100), '0' + u8(i / 10 % 10), '0' + u8(i % 10), '"'}
		n += copy(buf[n:], item[:])
	}
	n += copy(buf[n:], `],"concurrency":`)
	buf[n] = '0' + u8(width)
	n += 1
	n += copy(buf[n:], tail)
	return buf[:n], true
}

Plan :: struct {
	typed: fp.Plan,
	normal: local.Owner,
	view: fr.Window_View,
	plan: ^fr.Plan,
}

open_normal_plan :: proc(p: ^Plan, source: []u8, a: mem.Allocator) -> bool {
	if p == nil || p.plan != nil {return false}
	caps := ph.run_caps(true, false)
	typed, diagnostic := ph.open_watched(source, caps, false, a)
	if diagnostic.code != .None {return false}
	p.typed = typed
	owner, code := local.open_owner(&p.typed, caps, a)
	if code != .None {
		close_plan(p)
		return false
	}
	p.normal, p.plan = owner, local.owner_plan(&owner)
	return true
}

close_plan :: proc(p: ^Plan) {
	local.release_owner(&p.normal)
	fp.release(&p.typed)
	p^ = {}
}
