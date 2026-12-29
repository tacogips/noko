package main

import "core:mem"
import "core:sys/posix"
import ci "../../callinputs"
import local "../../flowplan/local"
import fr "../../flowrun"
import phcli "../../planhost/cli"
import catalog "../../catalog"
import cs "../../callstep"
import "../../callstep/decide"
import fp "../../flowplan"
import ph "../../planhost"

@(private)
Call_Selectors :: struct {
	variant, scenario, execution, session: string,
	save: bool,
}

Prepared_Call :: struct {
	variant: fp.Prompt_Variant,
	input: cs.Selector_Input,
	scenario: ^ci.Scenario,
	source: cs.Execution_ID,
}

prepare_call :: proc(command: string, plan: ^fp.Plan, ordinal: fp.Step_Index, isolated: bool, selectors: Call_Selectors) -> (Prepared_Call, int) {
	if selectors == {} {return {}, 0}
	step, step_ok := fp.step(plan, ordinal)
	node, node_ok := fp.node(plan, step.node)
	if !step_ok || !node_ok {return {}, fail_direct(1, command, "invalid plan")}
	conversation := selectors.save || selectors.execution != "" || selectors.session != ""
	if (selectors.variant != "" || conversation) && (node.kind != .Agent || step.role != .Ordinary || node.role != .Assistant) {
		return {}, fail_direct(2, command, "invalid input", "selector requires an ordinary agent step")
	}
	out := Prepared_Call{input = {ordinal = u32(ordinal), node = node.id, variant = selectors.variant}}
	if selectors.save {out.input.mode = .Create}
	if selectors.execution != "" || selectors.session != "" {
		id, valid := cs.parse_conversation_ids(selectors.execution,selectors.session)
		if !valid {return {}, fail_direct(1,command,"denied")}
		out.source, out.input.mode = id, .Continue
	}
	if selectors.variant != "" {
		variant, found := fp.select_prompt_variant(plan, ordinal, selectors.variant)
		if !found {return {}, fail_direct(2, command, "invalid input", "unknown prompt variant")}
		prompt, checked := fp.variant_prompt(plan, variant, ordinal, node.id)
		if !checked {return {}, fail_direct(1, command, "invalid plan")}
		out.variant, out.input.prompt = variant, prompt
	}
	if selectors.scenario != "" {
		scenario, exit := load_call_scenario(command,selectors.scenario)
		if exit != 0 {return {}, exit}
		if !scenario_covers_call(scenario,plan,ordinal,isolated) {
			ci.release_scenario(&scenario)
			return {}, fail_direct(2,command,"invalid input","scenario does not cover the agent steps")
		}
		out.scenario = scenario
		out.input.mode, out.input.scenario = .Scenario, ci.scenario_digest(scenario)
	}
	return out, 0
}

Call_Pins :: struct {
	root: catalog.Verified_Root,
	target, caller: ^catalog.Selection,
	inputs: ph.Inputs,
	owner: catalog.Owner,
	held: bool,
}

@(private = "file")
match_call_pin :: proc(owner: ^catalog.Owner, prior: ^catalog.Selection, inputs: ph.Inputs) -> bool {
	if prior == nil {return true}
	reader := catalog.Caller{principal = "local", read = true}
	check, err := catalog.select_plan_inputs(owner, reader, prior.key, prior.revision, prior.instance, inputs, context.allocator)
	if err != .None {return false}
	return catalog.finish(&check) == .None
}

lock_call_pins :: proc(pins: ^Call_Pins) -> bool {
	if pins.held {return false}
	owner, err := catalog.open(pins.root, .Existing, context.allocator)
	if err != .None {return false}
	if !match_call_pin(&owner,pins.caller,{}) || !match_call_pin(&owner,pins.target,pins.inputs) {
		_ = catalog.close(&owner)
		return false
	}
	pins.owner, pins.held = owner, true
	return true
}

unlock_call_pins :: proc(pins: ^Call_Pins) -> bool {
	if !pins.held {return false}
	pins.held = false
	return catalog.close(&pins.owner) == .None
}

release_prepared_call :: proc(call: ^Prepared_Call) {
	ci.release_scenario(&call.scenario)
	call^ = {}
}

@(private = "file")
load_call_scenario :: proc(command, path: string) -> (^ci.Scenario,int) {
	project := catalog_project_directory()
	if project < 0 {return nil,fail_direct(1,command,"project root unavailable")}
	bytes, err := catalog.read_input_file(project,path,nil,context.allocator,stop=phcli.step_cancelled)
	close_err := posix.close(posix.FD(project))
	defer if bytes != nil {
		mem.zero_explicit(raw_data(bytes),len(bytes))
		delete(bytes,context.allocator)
	}
	if close_err != {} {return nil,fail_direct(1,command,"project root close failed")}
	if phcli.step_cancelled() {return nil,fail_direct(130,command,"cancelled")}
	if err == .Out_Of_Memory {return nil,fail_direct(1,command,"out of memory")}
	if err != .None {return nil,fail_direct(2,command,"invalid input","unreadable or unsafe scenario")}
	scenario, reason := ci.parse_scenario(bytes,fr.result_limit(.Agent,0),context.allocator)
	if reason == .Out_Of_Memory {return nil,fail_direct(1,command,"out of memory")}
	if reason != .None {return nil,fail_direct(2,command,"invalid input","invalid scenario")}
	return scenario,0
}

@(private = "file")
scenario_covers_call :: proc(scenario: ^ci.Scenario, plan: ^fp.Plan, ordinal: fp.Step_Index, isolated: bool) -> bool {
	summary, found := fp.summary(plan)
	if !found {return false}
	covered := false
	for i in 0..<summary.steps {
		if isolated && fp.Step_Index(i) != ordinal {continue}
		step, step_ok := fp.step(plan,fp.Step_Index(i))
		node, node_ok := fp.node(plan,step.node)
		if !step_ok || !node_ok {return false}
		if node.kind != .Agent {continue}
		if !ci.scenario_covers(scenario,node.id) {return false}
		covered = true
	}
	return covered
}

@(private = "file")
Pending_Scenario :: struct {
	slot: ^local.Slot,
	started: u64,
	response: ci.Response,
}

Scenario_Driver :: struct {
	scenario: ^ci.Scenario,
	pending: [fr.MAX_CONCURRENCY]Pending_Scenario,
}

@(private = "file")
script_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
	driver := (^Scenario_Driver)(ctx)
	for &p in driver.pending {
		if p.slot != nil {continue}
		response := ci.next_response(driver.scenario,slot.effect.node_id)
		if response.kind != .Output {
			local.complete(slot,.Failed,nil)
		} else if response.delay_ms == 0 {
			local.complete(slot,.Ok,response.output)
		} else {
			p = {slot,phcli.step_now_ms(),response}
		}
		return true
	}
	return false
}

@(private = "file")
script_join :: proc(ctx: rawptr, slot: ^local.Slot) {
	driver := (^Scenario_Driver)(ctx)
	for &p in driver.pending {
		if p.slot != slot {continue}
		local.complete(slot,.Cancelled,nil)
		p = {}
		return
	}
}

@(private = "file")
script_wait :: proc(ctx: rawptr, ms: u64) {
	driver := (^Scenario_Driver)(ctx)
	fr.darwin_wait(nil,ms)
	now := phcli.step_now_ms()
	for &p in driver.pending {
		if p.slot == nil {continue}
		remaining, live := local.remaining(p.slot)
		disposition := local.Disposition.None
		if local.stop_requested(p.slot) || phcli.step_cancelled() {
			disposition = .Cancelled
		} else if !live || remaining == 0 || now < p.started {
			disposition = .Timed_Out
		} else if now-p.started >= u64(p.response.delay_ms) {
			disposition = .Ok
		}
		if disposition != .None {
			local.complete(p.slot,disposition,p.response.output)
			p = {}
		}
	}
}

script_driver :: proc(ctx: ^Scenario_Driver, call: ^Prepared_Call) -> local.Driver {
	ctx.scenario = call.scenario
	return {ctx=ctx,start=script_start,join=script_join,wait=script_wait,
		now_ms=fr.darwin_now_ms,cancelled=fr.darwin_cancelled,variant=call.variant}
}

prepare_call_conversation :: proc(command: string, prepared: ^Prepared_Call, store: cs.Store_Root,
                                 target: decide.Binding, caller: ^decide.Binding, grant: ^fr.Grant,
                                 conversation: ^cs.Conversation) -> (^cs.Conversation,int) {
	if prepared.input.mode != .Create && prepared.input.mode != .Continue {return nil,0}
	if grant == nil || grant.route != .Claude_Code || grant.model == "" {return nil,fail_direct(1,command,"denied")}
	scope, ok := cs.make_conversation_scope(store,caller,grant.executable,grant.working_dir,grant.home,grant.model)
	if !ok {return nil,fail_direct(1,command,"denied")}
	conversation.scope = scope
	if prepared.input.mode == .Continue {
		if cs.lookup_conversation(store,prepared.source,target,conversation) != .None {
			return nil,fail_direct(1,command,"denied")
		}
		prepared.input.source = conversation.source.seal
	}
	return conversation,0
}

call_agent_context :: proc(c: ^cs.Conversation, run_id: u64, step: fp.Step_Index, prepared: ^Prepared_Call) -> fr.Call_Agent_Conversation {
	if c == nil {return {}}
	return {resume_id=cs.vendor_id(&c.source.event),run_id=run_id,ordinal=u32(step),node=prepared.input.node}
}

capture_call_event :: proc(c: ^cs.Conversation, active: ^fr.Call_Agent_Conversation) {
	if c == nil || active == nil || active.event.length == 0 {return}
	#assert(len(c.event.bytes) == len(active.event.bytes))
	c.issued = {active.ticket.run_id,active.ticket.step,active.ticket.serial}
	c.event = {kind=.Claude_Success,length=active.event.length,bytes=active.event.bytes}
}
