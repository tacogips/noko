#+build darwin
package webmodel

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import adapter "../../../adapter"
import web "../../../connectors/web"
import store "../../../connectors/webcollect"
import transport "../../../connectors/transport"
import mc "../../../modelconfig"
import settings "../../../modelconfig/store"
import agent "../../../../vendor/miko/agent"

Owner :: struct {
	home: string,
	model, executable, agent_home, agent_cwd: string,
	request: web.Model_Request,
	ticket: store.Approval_Ticket,
	cancel: ^transport.Cancel,
	// Optional host policy, consulted just before authorization and again
	// before starting the turn. Used by the fixture to revoke a live grant.
	policy: proc(data: rawptr) -> bool,
	policy_data: rawptr,
	admitted: bool,
}

host :: proc(o: ^Owner) -> web.Host {
	return {data = o, cancel = o.cancel, mutation = mutation, model_scope = model_scope, model_admit = model_admit, model_turn = model_turn}
}

destroy :: proc(o: ^Owner) {
	store.approval_discard(o.home, &o.ticket)
	delete(o.model)
	delete(o.executable)
	delete(o.agent_home)
	delete(o.agent_cwd)
	o^ = {}
}

@(private)
live :: proc(data: rawptr) -> bool {
	o := cast(^Owner)data
	return (o.cancel == nil || sync.atomic_load(&o.cancel.flag) == 0) &&
	       (o.policy == nil || o.policy(o.policy_data))
}

@(private)
cancelled :: proc(data: rawptr) -> bool {
	cancel := cast(^transport.Cancel)data
	return cancel != nil && sync.atomic_load(&cancel.flag) != 0
}

@(private)
mutation :: proc(data: rawptr, r: web.Mutation_Request, cancel: ^transport.Cancel) -> bool {
	o := cast(^Owner)data
	sum := store.body_sha256(r.body)
	want := store.Approval{url = r.url, method = web.verb_name(r.method), body_sha256 = string(sum[:])}
	return !cancelled(cancel) && store.approval_check(o.home, want, .Mutation, permit = live, data = data)
}

@(private)
model_record :: proc(request: web.Model_Request, model: string) -> store.Approval {
	return {url = request.url, key = request.key, action = web.strategy_action_name(request.action),
	        revision = request.revision, route = mc.route_name(.Claude_Code), model = model}
}

@(private)
model_scope :: proc(data: rawptr, request: web.Model_Request) -> bool {
	o := cast(^Owner)data
	return live(data) && store.approval_check(o.home, model_record(request, ""), .Model_Scope)
}

@(private)
model_admit :: proc(data: rawptr, request: web.Model_Request) -> web.Status {
	o := cast(^Owner)data
	if o.admitted || o.model != "" || !live(data) {return .Permission_Denied}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return .Memory}
	defer virtual.arena_destroy(&arena)
	config, status := settings.load(o.home, virtual.arena_allocator(&arena))
	if status == .Memory {return .Memory}
	if status != .Ready {return .Unsupported}
	configured := mc.resolve(&config, .Claude_Code, "").model
	if configured == "" {return .Unsupported}
	vars := [?]string{"NOKO_RESEARCH_AGENT", "NOKO_RESEARCH_AGENT_HOME", "NOKO_RESEARCH_AGENT_CWD"}
	values := [?]^string{&o.executable, &o.agent_home, &o.agent_cwd}
	for name, i in vars {
		value, found := os.lookup_env_alloc(name, context.allocator)
		values[i]^ = value
		if !found || value == "" {return .Unsupported}
	}
	if !launcher_safe(o.executable) || !private_directory(o.agent_home) || !private_directory(o.agent_cwd) ||
	   within(o.executable, o.agent_home) || within(o.executable, o.agent_cwd) {return .Unsupported}
	var_err: mem.Allocator_Error
	o.model, var_err = strings.clone(configured)
	if var_err != nil {return .Memory}
	when web.MUTANT != "model_ignore_grant" {
		if !store.approval_check(o.home, model_record(request, o.model), .Model_Reserve, &o.ticket, live, o) {
			return .Permission_Denied
		}
	}
	o.request = request
	o.admitted = true
	return .Ok
}

@(private)
Prompt :: struct {
	untrusted_web_page: string,
}

@(private)
model_turn :: proc(data: rawptr, request: web.Model_Request, text: string, cancel: ^transport.Cancel,
                   allocator: mem.Allocator) -> (string, web.Status) {
	o := cast(^Owner)data
	if !o.admitted || o.request != request || !live(data) || cancelled(cancel) {return "", .Permission_Denied}
	o.admitted = false
	if len(text) > web.MAX_MODEL_INPUT {return "", .Too_Large}
	if !launcher_safe(o.executable) || !private_directory(o.agent_home) || !private_directory(o.agent_cwd) {
		return "", .Unsupported
	}
	prompt, err := json.marshal(Prompt{text})
	if err != nil {return "", .Memory}
	defer delete(prompt)
	id_buf: [96]u8
	run_id := fmt.bprintf(id_buf[:], "web-%d-%d", os.get_pid(), time.to_unix_nanoseconds(time.now()))
	identity := adapter.Step_Identity{run_id, web.strategy_action_name(request.action), request.key, 1}
	step := adapter.Step{
		identity = identity, route = .Claude_Code, permission = .Deny_All, access = .Locked, effort = .Medium,
		model = o.model, prompt = string(prompt), system_prompt = web.MODEL_SYSTEM_PROMPT,
	}
	auth := adapter.authorize(identity, .Claude_Code, .Deny_All)
	environment := [?]agent.Env_Entry{{"HOME", o.agent_home}, {"TMPDIR", o.agent_home}, {"PATH", "/usr/bin:/bin"}}
	launch := adapter.Launch{executable = o.executable, working_dir = o.agent_cwd, env = environment[:]}
	snapshot: store.Strategy_Read
	rule, st := store.strategy_read(o.home, request.key, request.url, &snapshot)
	if request.revision == 0 {
		if st != .Missing {return "", .Permission_Denied}
	} else if st != .Ok || rule.revision != request.revision {
		return "", .Permission_Denied
	}
	when web.MUTANT != "model_ignore_grant" {
		if !store.approval_check(o.home, model_record(request, o.model), .Model_Finish, &o.ticket, live, o) {
			return "", .Permission_Denied
		}
	}
	if cancelled(cancel) {return "", .Permission_Denied}
	outcome := adapter.run_claude_step(step, &auth, launch, {deadline_ms = 120_000, max_result_bytes = web.MAX_MODEL_ANSWER}, {},
	                                  {requested = cancelled, ctx = cancel}, context.allocator)
	defer adapter.free_step_outcome(&outcome, context.allocator)
	if cancelled(cancel) {return "", .Timeout}
	if outcome.reason == .Output_Exceeded {return "", .Too_Large}
	if outcome.reason != .None {return "", .Protocol}
	if outcome.stop != .Completed {return "", .Protocol}
	if len(outcome.result_text) > web.MAX_MODEL_ANSWER {return "", .Too_Large}
	answer, copied := strings.clone(outcome.result_text, allocator)
	if copied != nil {return "", .Memory}
	return answer, .Ok
}
