#+build darwin
package researchcli

// One foreground turn through the Miko backed Claude Code adapter.

import "../adapter"
import rs "../research"
import agent "../../vendor/miko/agent"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:sys/posix"

@(private)
TURN_DEADLINE_MS :: 120_000

@(private)
SYSTEM_PROMPT :: "Answer the research question from the supplied snippets only. Reply with exactly one JSON object and no other text. " +
	"Fields: answer_markdown (string), cited_doc_keys (array of supplied doc_key strings), needs_research_drone (boolean), research_plan (string)."

@(private)
interrupted: bool

@(private)
on_signal :: proc "c" (sig: posix.Signal) {
	sync.atomic_store(&interrupted, true)
}

@(private)
on_pipe :: proc "c" (sig: posix.Signal) {}

@(private)
cancel_requested :: proc(ctx: rawptr) -> bool {
	return sync.atomic_load(&interrupted)
}

@(private)
Answer :: struct {
	markdown: string,
	cited:    []string,
}

@(private)
answer_release :: proc(a: ^Answer) {
	delete(a.markdown)
	for key in a.cited {delete(key)}
	delete(a.cited)
	a^ = {}
}

// Strict decoding of the structured turn. A plan is never an answer.
@(private)
decode_answer :: proc(text: string, sources: []Source) -> (out: Answer, problem: string) {
	invalid :: "research agent returned an invalid answer"
	value, err := json.parse(transmute([]u8)text, json.DEFAULT_SPECIFICATION, true)
	if err != .None {return {}, invalid}
	defer json.destroy_value(value)
	object, ook := value.(json.Object)
	if !ook {return {}, invalid}
	markdown, mok := object["answer_markdown"].(json.String)
	cited, cok := object["cited_doc_keys"].(json.Array)
	drone, dok := object["needs_research_drone"].(json.Boolean)
	_, pok := object["research_plan"].(json.String)
	if !mok || !cok || !dok || !pok {return {}, invalid}
	if bool(drone) {return {}, "research drone execution is unavailable"}
	if len(strings.trim_space(string(markdown))) == 0 {return {}, invalid}
	keys := make([dynamic]string)
	for item in cited {
		key, kok := item.(json.String)
		found := false
		if kok {
			for s in sources {
				if s.key == string(key) {found = true}
			}
		}
		if !found {
			partial := Answer{cited = keys[:]}
			answer_release(&partial)
			return {}, "answer cites a document outside retrieved sources"
		}
		append(&keys, strings.clone(string(key)))
	}
	out.markdown = strings.clone(string(markdown))
	out.cited = keys[:]
	return out, ""
}

@(private)
run_agent :: proc(b: ^Binding, request_id, question: string, sources: []Source) -> (out: Answer, problem: string) {
	prompt := strings.builder_make()
	defer strings.builder_destroy(&prompt)
	strings.write_string(&prompt, `{"question":`)
	json_string(&prompt, question)
	strings.write_string(&prompt, `,"snippets":[`)
	for s, i in sources {
		if i > 0 {strings.write_byte(&prompt, ',')}
		strings.write_string(&prompt, `{"doc_key":`)
		json_string(&prompt, s.key)
		strings.write_string(&prompt, `,"text":`)
		json_string(&prompt, s.text)
		strings.write_byte(&prompt, '}')
	}
	strings.write_string(&prompt, "]}")

	identity := adapter.Step_Identity{workflow_execution_id = request_id, step_id = "research", node_id = "research-answer", execution_index = 1}
	step := adapter.Step{
		identity = identity, route = .Claude_Code, permission = .Deny_All, effort = .Medium,
		model = rs.MODEL_ID, prompt = strings.to_string(prompt), system_prompt = SYSTEM_PROMPT,
	}
	auth := adapter.authorize(identity, .Claude_Code, .Deny_All)
	home := b.dirs[.Agent_Home].path
	environment := [3]agent.Env_Entry{
		{name = "HOME", value = home},
		{name = "TMPDIR", value = home},
		{name = "PATH", value = "/usr/bin:/bin"},
	}
	launch := adapter.Launch{executable = b.agent, working_dir = b.dirs[.Agent_Cwd].path, env = environment[:]}
	outcome := adapter.run_claude_step(step, &auth, launch, adapter.Limits{deadline_ms = TURN_DEADLINE_MS}, agent.Event_Sink{},
		agent.Cancel{requested = cancel_requested}, context.allocator)
	defer adapter.free_step_outcome(&outcome, context.allocator)
	if outcome.reason != .None {return {}, "research agent did not complete"}
	return decode_answer(outcome.result_text, sources)
}
