#+build darwin
package researchcli

// One foreground answer turn through the Miko backed Claude Code adapter.

import "../adapter"
import rs "../research"
import wb "../workboard"
import agent "../../vendor/miko/agent"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"

@(private)
TURN_DEADLINE_MS :: 120_000

@(private)
SYSTEM_PROMPT :: "Answer the research question from the supplied snippets and drone_outputs only. Reply with exactly one JSON object and no other text. " +
	"Fields: answer_markdown (string), cited_doc_keys (array of supplied doc_key strings), needs_research_drone (boolean), research_plan (string). " +
	"If they are not enough, set needs_research_drone to true and write in research_plan the complete task for one read-only agent; its answer is then added to drone_outputs. " +
	"At most two drones run per question. Otherwise research_plan is an empty string."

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
	if ctx == nil {return sync.atomic_load(&interrupted)}
	return attempt_problem(cast(^Binding)ctx) != ""
}

@(private)
Answer :: struct {
	allocator: mem.Allocator,
	markdown:  string,
	cited:     []string,
}

@(private)
answer_release :: proc(a: ^Answer) {
	delete(a.markdown, a.allocator)
	for key in a.cited {delete(key, a.allocator)}
	delete(a.cited, a.allocator)
	a^ = {}
}

// Strict decoding of the structured turn. A plan is never an answer. When the
// turn asks for a drone only the plan is returned, as an owned copy; else plan
// is empty. A failed allocation refuses the whole turn: no citation is dropped.
@(private)
decode_answer :: proc(text: string, sources: []Source, allocator := context.allocator, run_only := false) -> (out: Answer, plan: string, problem: string) {
	invalid :: "research agent returned an invalid answer"
	exhausted :: "research answer did not fit in memory"
	value, err := json.parse(transmute([]u8)text, json.DEFAULT_SPECIFICATION, true, allocator)
	if err == .Out_Of_Memory {return {}, "", exhausted}
	if err != .None {return {}, "", invalid}
	defer json.destroy_value(value, allocator)
	object, ook := value.(json.Object)
	if !ook {return {}, "", invalid}
	markdown, mok := object["answer_markdown"].(json.String)
	cited, cok := object["cited_doc_keys"].(json.Array)
	drone, dok := object["needs_research_drone"].(json.Boolean)
	research_plan, pok := object["research_plan"].(json.String)
	if !mok || !cok || !dok || !pok {return {}, "", invalid}
	if run_only && (bool(drone) || len(research_plan) != 0) {return {}, "", invalid}
	if bool(drone) {
		wanted := string(research_plan)
		if len(strings.trim_space(wanted)) == 0 || len(wanted) > rs.MAX_TURN_BYTES {return {}, "", invalid}
		copied, cerr := strings.clone(wanted, allocator)
		if cerr != nil {return {}, "", exhausted}
		return {}, copied, ""
	}
	if len(strings.trim_space(string(markdown))) == 0 {return {}, "", invalid}
	built := Answer{allocator = allocator}
	published := false
	defer if !published {answer_release(&built)}
	keys, kerr := make([]string, len(cited), allocator)
	if kerr != nil {return {}, "", exhausted}
	built.cited = keys
	for item, i in cited {
		key, kok := item.(json.String)
		found := false
		if kok {
			for s in sources {
				if s.key == string(key) {found = true}
			}
		}
		if !found {return {}, "", "answer cites a document outside retrieved sources"}
		own, cerr := strings.clone(string(key), allocator)
		if cerr != nil {return {}, "", exhausted}
		built.cited[i] = own
	}
	body, berr := strings.clone(string(markdown), allocator)
	if berr != nil {return {}, "", exhausted}
	built.markdown = body
	published = true
	return built, "", ""
}

@(private)
run_agent :: proc(b: ^Binding, request_id: string, round: int, topic: wb.Topic_ID, question: string, sources: []Source, outputs: []string) -> (out: Answer, plan: string, problem: string) {
	prompt := out_make(context.allocator)
	defer out_release(&prompt)
	put(&prompt, `{"question":`)
	json_string(&prompt, question)
	put(&prompt, `,"snippets":[`)
	for s, i in sources {
		if i > 0 {put(&prompt, ",")}
		put(&prompt, `{"doc_key":`)
		json_string(&prompt, s.key)
		put(&prompt, `,"text":`)
		json_string(&prompt, s.text)
		put(&prompt, "}")
	}
	put(&prompt, `],"drone_outputs":`)
	json_strings(&prompt, outputs)
	put(&prompt, "}")
	// A cut prompt is never sent.
	if prompt.failed {return {}, "", "research prompt did not fit in memory"}

	identity := adapter.Step_Identity{workflow_execution_id = request_id, step_id = "research", node_id = "research-answer", execution_index = u32(round + 1)}
	step := adapter.Step{
		identity = identity, route = .Claude_Code, permission = .Deny_All, effort = .Medium,
		model = b.model, prompt = out_string(&prompt), system_prompt = SYSTEM_PROMPT,
	}
	auth := adapter.authorize(identity, .Claude_Code, .Deny_All)
	home := b.dirs[.Agent_Home].path
	environment := [3]agent.Env_Entry{
		{name = "HOME", value = home},
		{name = "TMPDIR", value = home},
		{name = "PATH", value = "/usr/bin:/bin"},
	}
	launch := adapter.Launch{executable = b.agent, working_dir = b.dirs[.Agent_Cwd].path, env = environment[:]}
	if why := attempt_problem(b); why != "" {return {}, "", why}
	if !policy_admit(b, topic) {return {}, "", "research topic is not available"}
	if why := confirm_answer_run(b, topic); why != "" {return {}, "", why}
	// lifetime: b and its active attempt remain valid through the synchronous adapter drain.
	outcome := adapter.run_claude_step(step, &auth, launch, adapter.Limits{deadline_ms = TURN_DEADLINE_MS}, agent.Event_Sink{},
		agent.Cancel{ctx = b, requested = cancel_requested}, context.allocator)
	defer adapter.free_step_outcome(&outcome, context.allocator)
	if why := attempt_problem(b); why != "" {return {}, "", why}
	if outcome.reason != .None {return {}, "", "research agent did not complete"}
	return decode_answer(outcome.result_text, sources, run_only = b.run != nil)
}
