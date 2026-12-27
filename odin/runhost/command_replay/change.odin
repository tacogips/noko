package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import q "../../../vendor/raven/quint-odin"
import cr "../../commandrun"
import fpl "../../flowplan"
import local "../../flowplan/local"
import rs "../../runstate"
import runhost ".."

Change_Input :: struct {
	tracked, grant, shared, before_ok, after_ok, changed, late: bool,
	limit: i64,
}
Observation :: struct {
	admitted,bound,started,failed: bool,
	capture,total,modified,inline,omitted,receipt: u64,
	digest: [64]u8,
}

decode_change :: proc(value: q.Value) -> (v: Change_Input, err: q.Decode_Error) {
	r := q.expect_record(value) or_return
	q.require_exact_fields(r,{"tracked","grant","shared","beforeOk","afterOk","changed","late","limit"}) or_return
	v.tracked = q.expect_bool(q.field_value(r,"tracked")) or_return
	v.grant = q.expect_bool(q.field_value(r,"grant")) or_return
	v.shared = q.expect_bool(q.field_value(r,"shared")) or_return
	v.before_ok = q.expect_bool(q.field_value(r,"beforeOk")) or_return
	v.after_ok = q.expect_bool(q.field_value(r,"afterOk")) or_return
	v.changed = q.expect_bool(q.field_value(r,"changed")) or_return
	v.late = q.expect_bool(q.field_value(r,"late")) or_return
	v.limit = q.expect_int(q.field_value(r,"limit"),i64) or_return
	return v,nil
}

decode_observation :: proc(value: q.Value) -> (o: Observation, err: q.Decode_Error) {
	r := q.expect_record(value) or_return
	q.require_exact_fields(r,{"admitted","bound","started","failed","capture","total","modified","inline","omitted","receipt","digest"}) or_return
	o.admitted = q.expect_bool(q.field_value(r,"admitted")) or_return
	o.bound = q.expect_bool(q.field_value(r,"bound")) or_return
	o.started = q.expect_bool(q.field_value(r,"started")) or_return
	o.failed = q.expect_bool(q.field_value(r,"failed")) or_return
	o.capture = number(r,"capture") or_return
	o.total = number(r,"total") or_return
	o.modified = number(r,"modified") or_return
	o.inline = number(r,"inline") or_return
	o.omitted = number(r,"omitted") or_return
	o.receipt = number(r,"receipt") or_return
	text := q.expect_string(q.field_value(r,"digest")) or_return
	if len(text) != 0 && len(text) != len(o.digest) {return {},bad("change digest size")}
	copy(o.digest[:],text)
	return o,nil
}

compare_observation :: proc(w,g: Observation, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs,"observation.admitted",w.admitted,g.admitted)
	ok = q.check_field(diffs,"observation.bound",w.bound,g.bound) && ok
	ok = q.check_field(diffs,"observation.started",w.started,g.started) && ok
	ok = q.check_field(diffs,"observation.failed",w.failed,g.failed) && ok
	ok = q.check_field(diffs,"observation.capture",w.capture,g.capture) && ok
	ok = q.check_field(diffs,"observation.total",w.total,g.total) && ok
	ok = q.check_field(diffs,"observation.modified",w.modified,g.modified) && ok
	ok = q.check_field(diffs,"observation.inline",w.inline,g.inline) && ok
	ok = q.check_field(diffs,"observation.omitted",w.omitted,g.omitted) && ok
	ok = q.check_field(diffs,"observation.receipt",w.receipt,g.receipt) && ok
	ok = q.check_field(diffs,"observation.digest",w.digest,g.digest) && ok
	return ok
}

trial_plan :: proc(input: Change_Input) -> string {
	opt, shared := "",""
	if input.tracked {
		opt = fmt.tprintf(`,"changeTracking":{{"rootIdentity":"1:2","pathsFrom":"/paths","observationInlineLimit":%d}}`,input.limit)
	}
	if input.shared {shared = `,"writeOwnership":{"mode":"shared-workspace"}`}
	return fmt.tprintf(`{{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{{"id":"s","kind":"literal","text":"[{{\"paths\":[\"x\"]}}]"}},{{"id":"w","kind":"command","command":{{"argv":["/bin/cat"],"output":"status"%s}}}},{{"id":"j","kind":"pass"}}],"steps":[{{"id":"s","nodeId":"s"}},{{"id":"w","nodeId":"w"}},{{"id":"j","nodeId":"j"}}],"transitions":[{{"fromStepId":"s","target":{{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{{"itemsFrom":""%s}}}}}}]}}`,opt,shared)
}

change_json_number :: proc(r: json.Object, field: string) -> (u64,bool) {
	v,ok := r[field].(json.Integer)
	return u64(v),ok && v >= 0
}

observe_envelope :: proc(bytes: []u8, o: ^Observation, a: mem.Allocator) -> bool {
	v,e := json.parse(bytes,.JSON,true,a)
	if e != nil {return false}
	defer json.destroy_value(v,a)
	obj,ok := v.(json.Object)
	if !ok {return false}
	text,has := obj["stdout"].(json.String)
	if !has {return false}
	inner,err := json.parse(transmute([]u8)string(text),.JSON,true,a)
	if err != nil {return false}
	defer json.destroy_value(inner,a)
	val,shape := inner.(json.Object)
	if !shape {return false}
	state,known := val["capture"].(json.String)
	if !known {return false}
	switch string(state) {
	case "incomplete":
		o.capture = 1
		_, has_digest := val["digest"]
		_, null_counts := val["counts"].(json.Null)
		return !has_digest && null_counts
	case "complete":
		o.capture = 2
		total := change_json_number(val,"total") or_return
		inline := change_json_number(val,"inline") or_return
		omitted := change_json_number(val,"omitted") or_return
		counts, valid := val["counts"].(json.Object)
		if !valid {return false}
		modified := change_json_number(counts,"modified") or_return
		digest, digested := val["digest"].(json.String)
		if !digested || len(digest) != len(o.digest) {return false}
		o.total,o.inline,o.omitted,o.modified = total,inline,omitted,modified
		copy(o.digest[:],string(digest))
		return true
	}
	return false
}

// Drive a one-item fixture through the same binding, start, render and receipt
// interfaces as the live worker. Before/after maps are fixture inputs.
change_trial :: proc(action: Action, out: ^Observation) -> bool {
	out^ = {}
	a := action.change
	text := trial_plan(a)
	s: State
	defer reset(&s)
	handle, diagnostic := fpl.compile(transmute([]u8)text,nil,context.allocator)
	if diagnostic.code != .None {return true}
	s.handle = handle
	out.admitted = true
	binding, bound := fpl.command_change_binding(&s.handle,1)
	out.bound = bound && binding == {0,1,0}
	tracking, tracked := fpl.command_change_tracking(&s.handle,1)
	if tracked && !out.bound {return true}
	owner, code := local.open_owner(&s.handle,{roles = {.Compute}, command = true, dynamic_items = true},context.allocator)
	if code != .None {return false}
	s.owner_view = owner
	s.plan = local.owner_plan(&s.owner_view)
	current,e := new(rs.Workspace)
	if e != nil {return false}
	s.current = current
	scratch,f := new(rs.Workspace)
	if f != nil {return false}
	s.scratch = scratch
	s.identity = {run_id = RUN_ID, definition = {0 = 1}, policy = {0 = 2}}
	h := rs.Header{identity = s.identity, limit = 8, deadline_ms = 1000, commands = true, dynamic_items = true}
	if !rs.create(s.current,s.plan,h) || !propose(&s,{event = {op = .Reserve}},sample(10)) {return false}
	source := rs.active_view(s.current)[0].key
	if !propose(&s,{event = {op = .Dispatch,key = source}},sample(10)) ||
		!propose(&s,{event = {op = .Complete,key = source,outcome = .Success}},sample(10)) ||
		!propose(&s,{event = {op = .Reserve}},sample(10)) {return false}
	key := rs.active_view(s.current)[0].key
	if !propose(&s,{event = {op = .Dispatch,key = key}},sample(10)) {return false}
	entry := rs.active_view(s.current)[0]
	right := runhost.Right{key = key, owner_token = 1, slot_generation = 1,
		dispatch_revision = entry.dispatch_revision,present = true}
	out.started = runhost.consume_start(&right,{
		live_key = key, has_live = true, dispatch_revision = entry.dispatch_revision,
		owner_ok = true, has_authority = a.grant && (!tracked || a.before_ok),
		clock_ok = true, remaining_ok = true,
	})
	if !out.started {return true}

	end := cr.End{kind = .Exited,code = 0 if action.ok else 1}
	capture: cr.Capture
	result: [cr.RESULT_BYTES]u8
	n: int
	ok: bool
	if tracked {
		changes: cr.Changes
		before := [1]cr.Observed_File{{"x",{size = 1}}}
		after := [1]cr.Observed_File{{"x",{size = 2 if a.changed else 1}}}
		if a.after_ok && !cr.merge_observations(before[:],after[:],&changes) {return false}
		picked, selected := cr.selection_digest({"x"})
		if !selected {return false}
		n,out.failed,ok = cr.render_change_result(result[:],.Status,false,end,&capture,{
			selection = picked,wave = key.ticket.wave,item = key.ticket.item,
			serial = key.ticket.serial,attempt = key.attempt,
		},.Complete if a.after_ok else .Unstable,&changes,tracking.observation_inline_limit,{})
		if !ok || !observe_envelope(result[:n],out,context.allocator) {return false}
	} else {
		n,out.failed,ok = cr.render_result(result[:],.Status,false,end,&capture)
		if !ok {return false}
	}
	slot := runhost.Slot{generation = 1,owner_token = 1,right = right,reply_outstanding = true,in_use = true}
	env := runhost.Envelope{slot_generation = 1,owner_token = 1,key = key,
		dispatch_revision = entry.dispatch_revision + u64(a.late)}
	if runhost.matches_reply(slot,rs.active_view(s.current),env) {
		command := rs.Command{event = {op = .Complete,key = key,outcome = .Failed if out.failed else .Success},
			payload = result[:n]}
		decision := rs.prepare(s.current,s.plan,s.identity,s.current.revision,sample(10),command,s.scratch)
		if decision.status != .Prepared {return false}
		// Reopen the same canonical record against the old head and exact
		// rendered bytes, without depending on the prepared workspace.
		if !rs.apply_record(s.current,s.plan,decision.record,result[:n],s.scratch) {return false}
		s.current,s.scratch = s.scratch,s.current
	}
	r, found := rs.receipt(s.current,key.ticket)
	if found {
		if r.output.size != u32(n) || r.disposition != (.Failure if out.failed else .Success) {return false}
		out.receipt = r.attempt
	}
	return true
}
