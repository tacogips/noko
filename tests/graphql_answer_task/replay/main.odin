// Separate consumer of the public answer decisions. Each argument is one recorded
// step of one trace, comma separated in the order of check.py FIELDS. State and
// effect counts are kept here from production outcomes and compared each step.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import th "../../../odin/taskhandover"

Field :: enum {
	Op,
	Identity,
	Supplied,
	Equal_Principal,
	Ids_Valid,
	Task_Equal,
	Question_Equal,
	Shape_Ok,
	Found,
	Current,
	Terminal,
	Presence,
	Generation_Same,
	Run_Same,
	Question_Same,
	Revision_Same,
	Owner_Free,
	Pin_Same,
	Value,
	Owner_Lost,
	Journal_Matches,
	Code,
	Pending,
	Answer_Count,
	Continuation_Count,
}

PARK_REVISION :: 12
// 208 key digits, then the little-endian Park revision.
UNIT :: "0123456789abcdef"
KEY_DIGITS :: UNIT + UNIT + UNIT + UNIT + UNIT + UNIT + UNIT + UNIT + UNIT + UNIT + UNIT + UNIT + UNIT
QUESTION :: KEY_DIGITS + "0c00000000000000"
OTHER_QUESTION :: KEY_DIGITS + "0d00000000000000"

State :: struct {
	pending:       bool,
	answers:       int,
	continuations: int,
}

flag :: proc(s: string) -> bool {
	return s == "true"
}

small :: proc(s: string) -> (v: int) {
	for i in 0 ..< len(s) {
		v = v * 10 + int(s[i] - '0')
	}
	return
}

code_name :: proc(c: th.Answer_Code) -> string {
	switch c {
	case .Ok:            return "Ok"
	case .Unauthorized:  return "Unauthorized"
	case .Invalid_Input: return "Invalid_Input"
	case .Not_Found:     return "Not_Found"
	case .Conflict:      return "Conflict"
	case .Internal:      return "Internal"
	}
	return ""
}

attempt :: proc(f: []string, state: ^State) -> th.Answer_Code {
	scope := th.Answer_Scope{generation = 1, run_id = 7, revision = PARK_REVISION, question = QUESTION}
	if !flag(f[Field.Revision_Same]) {scope.revision += 1}
	view := th.Answer_View{
		found = flag(f[Field.Found]), current = flag(f[Field.Current]), terminal = flag(f[Field.Terminal]),
		needs_answer = state.pending, presence = flag(f[Field.Presence]),
		generation = 1 if flag(f[Field.Generation_Same]) else 2,
		run_id = 7 if flag(f[Field.Run_Same]) else 8,
		question = QUESTION if flag(f[Field.Question_Same]) else OTHER_QUESTION,
	}
	if code := th.answer_view_code(scope, view); code != .Ok {return code}
	state.continuations += 1
	pinned := view.pin
	if !flag(f[Field.Pin_Same]) {view.pin.digest[0] = 1}
	admissions := 0
	if flag(f[Field.Owner_Free]) && th.answer_admit(scope, pinned, view) {admissions = 1}
	lost := f[Field.Owner_Lost]
	if admissions == 1 && lost != "beforeCommit" {
		state.pending = false
		state.answers += 1
	}
	delivery := th.Answer_Delivery.Confirmed
	if !flag(f[Field.Owner_Free]) {
		delivery = .Unavailable
	} else if admissions == 0 {
		delivery = .Refused
	} else if lost != "never" {
		delivery = .Failed
	}
	matches := flag(f[Field.Journal_Matches])
	evidence := th.Answer_Evidence{head_equal = true, park_found = true, answers = state.answers, value_equal = matches, packet_settled = !state.pending}
	return th.answer_settle_code(delivery, admissions, evidence)
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	state: State
	for line, index in os.args[1:] {
		f, err := strings.split(line, ",", context.temp_allocator)
		if err != nil || len(f) != len(Field) {os.exit(2)}
		code := "none"
		switch f[Field.Op] {
		case "init":
			state = {pending = true}
		case "request":
			code = code_name(th.answer_request_code({
				identity = flag(f[Field.Identity]),
				principal_supplied = flag(f[Field.Supplied]),
				principal_equal = flag(f[Field.Equal_Principal]),
				ids_valid = flag(f[Field.Ids_Valid]),
				task_equal = flag(f[Field.Task_Equal]),
				question_equal = flag(f[Field.Question_Equal]),
				answer_shape_ok = flag(f[Field.Shape_Ok]),
			}))
		case "attempt":
			code = code_name(attempt(f, &state))
		case "cli":
			if state.pending {
				state.pending = false
				state.answers += 1
			}
		case "reopen":
		case:
			os.exit(2)
		}
		if code != f[Field.Code] || state.pending != flag(f[Field.Pending]) ||
		   state.answers != small(f[Field.Answer_Count]) || state.continuations != small(f[Field.Continuation_Count]) {
			fmt.eprintfln("diverged at step %d: %s got %s", index, line, code)
			os.exit(1)
		}
	}
}
