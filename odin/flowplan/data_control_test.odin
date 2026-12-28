#+test
package flowplan

import ds "../datastep"
import "core:strings"
import "core:testing"

@(private = "file")
control_source :: proc(op, config, input_as: string) -> (string, bool) {
	source, err := strings.concatenate({
		`{"format":"noko-plan-2","id":"c","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"{}"},`,
		`{"id":"work","kind":"data","data":{"op":"`, op, `","config":`, config, `,"inputAs":"`, input_as, `"}}],`,
		`"steps":[{"id":"seed","nodeId":"seed"},{"id":"work","nodeId":"work"}],`,
		`"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}`,
	}, context.allocator)
	return source, err == nil
}

@(test)
control_plan_owns_config_and_refuses_literal_errors :: proc(t: ^testing.T) {
	Case :: struct {op: ds.Op, good, bad: string}
	for row in ([?]Case{
		{.Record_Manifest, `{"action":"partition","value":"{{input}}"}`, `{"action":"partition","value":{"entries":"{{rows}}","availableKeys":1}}`},
		{.Utterance_Match, `{"options":{"text":"{{text}}","requireWakePhrase":false}}`, `{"options":{"text":"{{text}}","wakePhrases":[]}}`},
		{.Progress_Tracker, `{"mode":"identity-sweep","event":"{{event}}"}`, `{"mode":"identity-sweep","event":{"token":"{{token}}","idle":0}}`},
		{.Time_Signal, `{"intervalMinutes":5.0}`, `{"intervalMinutes":"{{interval}}"}`},
	}) {
		for bad in ([2]bool{false,true}) {
			cfg := row.bad if bad else row.good
			source, allocated := control_source(ds.op_id(row.op), cfg, "json")
			if !testing.expect(t, allocated) {return}
			raw := transmute([]u8) source
			plan, d := compile(raw, nil, context.allocator)
			for &b in raw {b = 0}
			delete(source, context.allocator)
			if bad {
				testing.expect_value(t, d.code, Code.Invalid_Value)
				release(&plan)
				continue
			}
			defer release(&plan)
			if !testing.expect_value(t, d.code, Code.None) {continue}
			view, found := data(&plan, Node_Index(1))
			testing.expect(t, found && view.op == row.op && view.input_as == .Json)
			testing.expect_value(t, view.config, cfg)
			testing.expect_value(t, admit(&plan, {roles = {.Compute}, kinds = {.Data}}).code, Code.None)
		}
	}
	source, allocated := control_source("noko/time-signal", "{}", "text")
	if !testing.expect(t, allocated) {return}
	defer delete(source, context.allocator)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	defer release(&plan)
	testing.expect(t, d.code != .None)
}
