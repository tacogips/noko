#+build darwin
package runhost

import "core:mem"
import "core:strings"
import fc "../flowcore"
import fp "../flowplan"
import rs "../runstate"
import st "../runstore"
import sg "../stepgrant"
import wc "../workflowcall"

@(private)
mixed_claim_hash :: proc(d: rs.Mixed_Dispatch, source: rs.Ref, tree: [32]u8, name: wc.Call_Name, seal: [32]u8) -> [32]u8 {
	tree, name, seal := tree, name, seal
	tag :: "noko-mixed-child-1"
	bytes: [len(tag)+104+16+36+36+32+16+32]u8
	p := copy(bytes[:], tag)
	receipt_write_key(bytes[p:][:104],d.key)
	p += 104
	put_le(bytes[p:][:8],d.reservation_revision)
	put_le(bytes[p+8:][:8],d.dispatch_revision)
	p += 16
	receipt_write_ref(bytes[p:][:36],source)
	receipt_write_ref(bytes[p+36:][:36],d.input)
	p += 72
	copy(bytes[p:][:32],tree[:])
	copy(bytes[p+32:][:16],name[:])
	copy(bytes[p+48:][:32],seal[:])
	return sha256(bytes[:])
}

@(private)
mixed_source_of :: proc(plan: ^fc.Plan) -> (u32, bool) {
	for &step,i in plan.steps[:plan.n_steps] {
		if step.mixed.present {return u32(i), true}
	}
	return 0, false
}

@(private)
mixed_leaf_shape :: proc(ad: ^Admitted, id, input: string) -> bool {
	p := admitted_plan(ad)
	if !admitted_id_is(ad,id) || p.n_steps != 2 || p.n_nodes != 2 || plan_needs(p) != (sg.Needs{.Plugin}) {return false}
	seed := &p.steps[p.entry]
	if fc.plan_node_kind(p,p.entry) != .Literal || fc.plan_literal(p,p.entry) != input ||
	   seed.succ != .Local || seed.role != .Ordinary {return false}
	next := &p.steps[seed.a]
	if next.role != .Ordinary || next.succ != .Finish || fc.plan_node_kind(p,seed.a) != .Plugin {return false}
	entry, entry_ok := fp.step(&ad.handle,fp.Step_Index(p.entry))
	leaf, leaf_ok := fp.step(&ad.handle,fp.Step_Index(seed.a))
	plugin, known := fp.plugin(&ad.handle,fp.Node_Index(next.node))
	return entry_ok && leaf_ok && entry.projection == .Incoming && leaf.projection == .Incoming &&
		entry.advisory_size == 0 && leaf.advisory_size == 0 && known &&
		plugin.input_as == .Json && !plugin.repeatable && strings.contains(plugin.id,"/") &&
		plugin.version != "" && plugin.integrity != ""
}

@(private)
mixed_leaf_source :: proc(s: ^Session, out: ^Report, source: []u8, id: string, params: []fp.Parameter_Name) -> bool {
	if len(params) != 1 || !params[0].required || string(params[0].text[:params[0].n]) != "batch" {
		return call_refuse(out,"call_input",id)
	}
	// Two distinct probe values distinguish the required parameter operand
	// from any literal. The actual singleton is checked again at consumption.
	for input in ([2]string{"[]","[{}]"}) {
		ad, refusal := admit_bound(source,[]fp.Binding{{name = "batch", value = input}},s.a)
		if refusal != "" {return call_refuse(out,refusal,id)}
		valid := mixed_leaf_shape(&ad,id,input)
		admitted_release(&ad)
		if !valid {return call_refuse(out,"call_invalid",id)}
	}
	return true
}

@(private)
mixed_tree_valid :: proc(s: ^Session, out: ^Report) -> bool {
	source, mixed := mixed_source_of(s.plan)
	if !mixed {return true}
	tree := s.calls.tree
	target, ok := fc.mixed_target(s.plan,source,1)
	if !ok || tree == nil || s.calls.frame != nil || tree.callees.n != 1 ||
	   plan_needs(s.plan) != (sg.Needs{.Command}) ||
	   tree.callees.needs != sg.bits({.Command,.Plugin}) ||
	   tree.callees.rows[0].needs != sg.bits({.Plugin}) {
		return call_refuse(out,"corrupt_validate","")
	}
	row := &tree.callees.rows[0]
	sv, found := fp.step(&s.admitted.handle,fp.Step_Index(target.step))
	view, call := fp.workflow(&s.admitted.handle,sv.node)
	if !found || !call || row.id != view.id || row.digest != s.plan.steps[source].mixed.callee_digest ||
	   sha256(row.source) != row.digest {return call_refuse(out,"corrupt_validate",row.id)}
	params: [64]fp.Parameter_Name
	n, code := fp.declared_parameters(row.source,&params,s.a)
	if code != .None {return call_refuse(out,"call_invalid",row.id)}
	return mixed_leaf_source(s,out,row.source,row.id,params[:n])
}

@(private)
mixed_child_seal :: proc(s: ^Session) -> ([32]u8, bool) {
	if len(s.targets) != 1 || !s.req.plugins {return {}, false}
	scratch: Grant_Scratch
	grant := request_grant(&s.req,{.Plugin},"",s.targets[:],&scratch)
	return sg.seal(&grant)
}

@(private)
Mixed_Call_Entries :: struct {
	name: wc.Call_Name,
	allowed, record, child, invalid: bool,
}

@(private)
mixed_call_entry :: proc(ctx: rawptr, leaf: string) {
	state := (^Mixed_Call_Entries)(ctx)
	if leaf == "." || leaf == ".." {return}
	prefix, name, ok := wc.entry_parse(leaf)
	if !ok || !state.allowed || name != state.name {state.invalid = true; return}
	if prefix == 'r' {
		state.invalid = state.invalid || state.record
		state.record = true
	} else {
		state.invalid = state.invalid || state.child
		state.child = true
	}
}

@(private)
mixed_call_entries :: proc(tree: ^Call_Tree, d: rs.Mixed_Dispatch) -> (Mixed_Call_Entries, bool) {
	name, _ := wc.call_name({},d.key.ticket.serial,0)
	state := Mixed_Call_Entries{name = name, allowed = d.generation != 0}
	ok := call_entries(tree.calls_fd,&state,mixed_call_entry)
	return state, ok && !state.invalid
}

@(private)
mixed_call_record :: proc(s: ^Session, d: rs.Mixed_Dispatch, name: wc.Call_Name, id: u64) -> ([wc.RECORD_BYTES]u8, bool) {
	tree := s.calls.tree
	leaf: [34]u8
	data: [wc.RECORD_BYTES]u8
	n, reason := read_private_file(tree.calls_fd,wc.entry_name('r',name,&leaf),data[:],len(data),tree.device)
	if reason != .None {return {}, false}
	record, valid := wc.record_decode(name,data[:n])
	t := d.key.ticket
	if !valid || record.parent != (wc.Call_Name{}) || record.serial != t.serial ||
	   record.item != t.item || record.depth != 1 || record.callee != 0 || record.run_id != id ||
	   string(record.step[:record.step_n]) != fc.plan_step_id(s.plan,t.step) {return {}, false}
	return data, true
}

// Read-only validation of a child whose output the parent is accepting or
// has already accepted. The current grant is needed only for the composite
// seal comparison. The same structural checks apply to read-only views.
@(private)
mixed_child_result :: proc(s: ^Session, d: rs.Mixed_Dispatch, input, output: []u8, fresh: bool) -> bool {
	tree := s.calls.tree
	if tree == nil || tree.callees.n != 1 || d.generation != 1 || d.key.identity != s.identity ||
	   d.key.ticket.item != 1 || d.input != ref_of(input) {return false}
	state, entries_ok := mixed_call_entries(tree,d)
	if !entries_ok || !state.child || !state.record {return false}
	name, id := wc.call_name({},d.key.ticket.serial,0)
	row := &tree.callees.rows[0]
	record_bytes, record_ok := mixed_call_record(s,d,name,id)
	if !record_ok {return false}
	leaf: [34]u8
	child_name := wc.entry_name('c',name,&leaf)
	child, cr := open_named_dir(tree.calls_fd,child_name)
	if cr != .None {return false}
	defer close_fd(child)
	host_name: [18]u8
	copy(host_name[:2],"h-")
	hex := id_hex(id)
	copy(host_name[2:],hex[:])
	host, hr := open_named_dir(child,string(host_name[:]))
	if hr != .None {return false}
	defer close_fd(host)
	check := Session_Read_Check{
		root = child, host = host, device = s.device,
		host_name = string(host_name[:]), binding_size = BINDING_BYTES, receipt_size = RECEIPT_BYTES,
		pin_fd = -1,
	}
	child_path: [1280]u8
	path_n := copy(child_path[:], tree.root[:tree.root_n])
	path_n += copy(child_path[path_n:],"/")
	path_n += copy(child_path[path_n:],child_name)
	check.root_path = string(child_path[:path_n])
	bfd, br := session_open_file(host,"binding",s.device,check.binding_bytes[:])
	if br != .None {return false}
	defer close_fd(bfd)
	check.binding = bfd
	rfd, er := session_open_file(host,"receipt",s.device,check.receipt_bytes[:])
	if er != .None {return false}
	defer close_fd(rfd)
	check.receipt = rfd
	ack, info, why := session_pair_verified(host,s.device,&check,id)
	if why != .None {return false}
	defer session_check_release(&check)
	header := info.header
	if info.kind != .Ordinary || info.version != .Plan_1 || check.contract != .V1 ||
	   !header.commands || header.dynamic_items || header.monitored || header.identity.definition != row.digest ||
	   ack.terminal.cause != .Succeeded || ack.terminal.sink != ref_of(output) ||
	   header.start_ms < s.header.start_ms ||
	   header.start_ms + header.deadline_ms < s.header.start_ms+s.header.deadline_ms {return false}
	if fresh {
		seal, ok := mixed_child_seal(s)
		if !ok || info.fingerprint != mixed_claim_hash(d,s.head.mixed.source.output,tree.digest,name,seal) {return false}
	}
	source, alloc_error := make([]u8,len(row.source)+1,s.a)
	if alloc_error != nil {return false}
	defer {
		mem.zero_explicit(raw_data(source),len(source))
		delete(source,s.a)
	}
	sfd, n, read := open_private_file(host,"source",source,len(row.source),s.device)
	if read != .None {return false}
	defer close_fd(sfd)
	if sha256(source[:n]) != row.digest {return false}
	batch := string(input)
	ad, refusal := admit_bound(source[:n],[]fp.Binding{{name = "batch",value = batch}},s.a)
	if refusal != "" {return false}
	defer admitted_release(&ad)
	if !mixed_leaf_shape(&ad,row.id,batch) || check_admitted_pin(info,check.pin_bytes,&ad) != .None {return false}
	plan := admitted_plan(&ad)
	if header.limit != min(tree.callees.max_steps,ad.max_issues) {return false}
	work, alloc := new([2]rs.Workspace,s.a)
	if alloc != nil {return false}
	defer {
		mem.zero_explicit(work,size_of([2]rs.Workspace))
		free(work,s.a)
	}
	rctx := Result_Ctx{host_fd = host, device = s.device, identity = header.identity}
	head, summary, status := st.committed_replay(child,header,plan,ack.revision,ack.chain,result_reader,&rctx,
		&work[0],&work[1],session_read_final_check,&check)
	if status.reason != .None || head == nil || summary.terminal != ack.terminal {return false}
	end, result, terminal := rs.terminal_result(head)
	if !terminal || end != ack.terminal || end.used != 2 ||
	   fc.plan_node_kind(plan,end.decisive.ticket.step) != .Plugin ||
	   string(result) != string(output) {return false}
	var_record: [wc.RECORD_BYTES]u8
	n, why = read_private_file(tree.calls_fd,wc.entry_name('r',name,&leaf),var_record[:],len(var_record),tree.device)
	return why == .None && n == len(var_record) && var_record == record_bytes &&
		dir_binding_ok(tree.calls_fd,wc.entry_name('c',name,&leaf),child,s.device) &&
		file_binding_size_ok(host,"source",sfd,s.device,u64(len(row.source))) &&
		session_read_final_check(&check)
}
