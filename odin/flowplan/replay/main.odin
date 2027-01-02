package main

import "core:mem"
import "core:os"
import fp ".."
import q "../../../vendor/raven/quint-odin"

FIELDS := [?]string{"op","arg","plan","allowed","result","target","joinStep","lastCaps"}

Action :: struct {op,arg: string}
Expected :: struct {
	plan, result, last: string,
	allowed: bool,
	target, join: i64,
}
State :: struct {owner: fp.Plan, observed: Expected}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row,FIELDS[:]) or_return
	v.op = q.expect_string(q.field_value(row,"op")) or_return
	v.arg = q.expect_string(q.field_value(row,"arg")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row,FIELDS[:]) or_return
	v.plan = q.expect_string(q.field_value(row,"plan")) or_return
	v.result = q.expect_string(q.field_value(row,"result")) or_return
	v.last = q.expect_string(q.field_value(row,"lastCaps")) or_return
	v.allowed = q.expect_bool(q.field_value(row,"allowed")) or_return
	v.target = q.expect_int(q.field_value(row,"target"),i64) or_return
	v.join = q.expect_int(q.field_value(row,"joinStep"),i64) or_return
	return
}

HEADER :: `{"format":"noko-plan-1","entryStepId":"a",
"nodes":[{"id":"start","kind":"literal","text":"yes"},{"id":"task","kind":"agent","role":"reviewer","requires":["D"]},{"id":"end","kind":"pass"}],
"steps":[{"id":"a","nodeId":"start"},{"id":"b","nodeId":"task"},{"id":"c","nodeId":"end"}],`
EQ :: `{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"yes"}}`
ALT :: `{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}}`
PAIR :: HEADER+`"id":"pair","transitions":[`+EQ+","+ALT+`]}`
REVERSED :: HEADER+`"id":"reversed","transitions":[`+ALT+","+EQ+`]}`
WAVE :: HEADER+`"id":"wave","transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"b","joinStepId":"c","fanoutDecl":{"items":["x","x"],"concurrency":2}}}]}`

apply_init :: proc(s: ^State, a: Action) -> bool {
	fp.release(&s.owner)
	s.observed = {result="empty",target=-1,join=-1}
	return a.op == "init" && a.arg == ""
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	v := &s.observed
	v.target,v.join = -1,-1
	switch a.op {
	case "build":
		if s.owner != nil {return false}
		source: string
		switch a.arg {
		case "pair": source = PAIR
		case "reversed": source = REVERSED
		case "wave": source = WAVE
		case "badTail": source = `{"format":"noko-plan-1","id":"bad","extends":"missing"}!`
		case: return false
		}
		d: fp.Diagnostic
		s.owner,d = fp.compile(transmute([]u8)source,nil,context.allocator)
		v.allowed,v.last = false,""
		if d.code == .Missing_Parent && s.owner == nil {
			v.plan,v.result = "","missingParent"
			return true
		}
		if d.code == .Invalid_Json && s.owner == nil {
			v.plan,v.result = "","syntax"
			return true
		}
		info, ok := fp.summary(&s.owner)
		if !ok || d.code != .None {return false}
		v.plan,v.result = info.id,"published"
	case "admit":
		caps := fp.Capabilities{roles={.Compute,.Reviewer},agent=true,dependencies={"D"}}
		switch a.arg {
		case "full":
		case "duplicate": caps.dependencies = {"D","D"}
		case "noRole": caps.roles = {.Compute}
		case "noAgent": caps.agent = false
		case "noDependency": caps.dependencies = nil
		case: return false
		}
		d := fp.admit(&s.owner,caps)
		v.allowed = d.code == .None
		switch a.arg {
		case "full": v.last = "full"
		case "duplicate": v.last = "duplicate"
		case "noRole": v.last = "noRole"
		case "noAgent": v.last = "noAgent"
		case "noDependency": v.last = "noDependency"
		}
		#partial switch d.code {
		case .None: v.result = "admitted"
		case .Internal: v.result = "invalidHandle"
		case .Duplicate_Id: v.result = "duplicateId"
		case .Denied:
			switch d.denial {
			case .Role: v.result = "denyRole"
			case .Dependency: v.result = "denyDependency"
			case .Agent: v.result = "denyAgent"
			case .None, .Command, .Kind, .Dynamic_Items: return false
			}
		case: return false
		}
	case "route":
		if !v.allowed || a.arg != "yes" && a.arg != "yet" {return false}
		info,ok := fp.summary(&s.owner)
		if !ok {return false}
		next,d := fp.route(&s.owner,info.entry,a.arg)
		if d.code != .None {return false}
		switch r in next {
		case fp.Next: v.result,v.target = "local",i64(r.step)
		case fp.Wave:
			e,found := fp.edge(&s.owner,r.edge)
			if !found || !e.wave || e.items != 2 || e.concurrency != 2 {return false}
			v.result,v.target,v.join = "fanout",i64(e.destination),i64(e.join)
		case fp.Finish,nil: return false
		}
	case "release":
		if s.owner == nil || a.arg != "" {return false}
		fp.release(&s.owner)
		if s.owner != nil {return false}
		v^ = {result="released",target=-1,join=-1}
	case: return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	v := &s.observed
	ok := q.check_field(diffs,"plan",e.plan,v.plan)
	ok = q.check_field(diffs,"result",e.result,v.result) && ok
	ok = q.check_field(diffs,"lastCaps",e.last,v.last) && ok
	ok = q.check_field(diffs,"allowed",e.allowed,v.allowed) && ok
	ok = q.check_field(diffs,"target",e.target,v.target) && ok
	return q.check_field(diffs,"joinStep",e.join,v.join) && ok
}

cleanup :: proc(s: ^State) {fp.release(&s.owner)}
action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(State,Expected,Action){
		name="flowplan",decode_action=decode_action,decode_expected=decode_expected,
		apply_init=apply_init,apply_step=apply_step,compare=compare,action_name=action_name,cleanup=cleanup,
	}
	os.exit(q.run_cli(driver))
}
