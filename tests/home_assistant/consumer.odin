package main

import "core:fmt"
import "core:os"
import "core:strings"
import fp "project:flowplan"

// An external consumer gets typed, plan-owned operands. The plan cannot
// supply catalog coordinates, revisions, instances or a grant selector.
main :: proc() {
	start := `{"format":"noko-plan-2","id":"t","entryStepId":"start","nodes":[{"id":"start","kind":"literal","text":"hi"},{"id":"s","kind":"native","native":`
	tail := `}],"steps":[{"id":"start","nodeId":"start"},{"id":"s","nodeId":"s"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"s"}}]}`
	inputs := [5]string{
		`{"op":"public.search","query":"desk"}`,
		`{"op":"homeassistant.state","entityId":"light.desk"}`,
		`{"op":"homeassistant.states","entityIds":[],"limit":1}`,
		`{"op":"homeassistant.config","context":{"nested":[1,true]}}`,
		`{"op":"homeassistant.service","domain":"light","service":"turn_on","target":{"entity_id":"light.desk"}}`,
	}
	want := [5]string{"public.search", "homeassistant.state", "homeassistant.states", "homeassistant.config", "homeassistant.service"}
	for input, index in inputs {
		source, err := strings.concatenate({start, input, tail})
		if err != nil {os.exit(1)}
		defer delete(source)
		plan, diag := fp.compile(transmute([]u8)source, nil, context.allocator)
		if plan == nil || diag.code != .None {
			fmt.eprintfln("%s: %v %v", want[index], diag.phase, diag.code)
			os.exit(1)
		}
		defer fp.release(&plan)
		op, view, ok := fp.native(&plan, fp.Node_Index(1))
		if !ok || fp.native_op_name(op) != want[index] {os.exit(2)}
		switch operand in view {
		case fp.Public_Search_View:
			if index != 0 || operand.query != "desk" {os.exit(3)}
		case fp.Public_Page_View, fp.Google_Service_View, fp.Gmail_View, fp.Wrike_View, fp.Resend_View, fp.DocumentOCR_View,
		     fp.Docs_View, fp.Sheets_View, fp.Drive_View, fp.Calendar_View, fp.Gmail_Action_View:
			os.exit(3)
		case fp.Home_View:
			if index == 0 || operand.operation != fp.Home_Operation(index) ||
			   operand.authority != {} || operand.workflow_id != "" || operand.sequence != 0 ||
			   operand.revision != {} || operand.instance != {} || operand.grant_digest != {} ||
			   operand.timeout_seconds != 10 {os.exit(4)}
			if index == 1 && operand.entity_id != "light.desk" ||
			   index == 2 && (operand.entity_ids != "[]" || operand.limit != 1) ||
			   index == 3 && operand.context_json != `{"nested":[1,true]}` ||
			   index == 4 && operand.target != `{"entity_id":"light.desk"}` {
				os.exit(5)
			}
		}
		fmt.println(want[index])
	}
}
