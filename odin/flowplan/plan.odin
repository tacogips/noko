package flowplan

import "core:mem"
import "../agentaccess"
import lv "../launchvalues"

Plan :: distinct rawptr
Param_Index :: distinct u32
Role :: enum u8 {Compute, Assistant, Reviewer}
Roles :: bit_set[Role;u8]
Capabilities :: struct {
	roles: Roles,
	dependencies: []string,
	agent: bool,
	command: bool,
	kinds: bit_set[Node_Kind; u16], // gated kinds the caller can run; empty refuses them
	dynamic_items: bool, // fan-out over items of a step result; false refuses it
}

@(private)
Stored_Id :: struct {
	span: Span,
	at: Location,
}

@(private)
Backing :: struct {
	allocator: mem.Allocator,
	source, pool: []u8,
	revision, instance: [32]u8,
	graph: Graph,
	workflow: Span,
	nodes, steps: [128]Stored_Id,
	roles: [128]Role,
	access: [128]agentaccess.Access, // agent nodes only; zero elsewhere
	deps: [64]Stored_Id,
	params: [64]Stored_Id,
	param_sizes: [64]u32,
	n_deps, n_params: u32,
	environment: [MAX_ENVIRONMENT_NAMES]Span,
	n_environment: u32,
	variants: [MAX_PROMPT_VARIANTS]Prompt_Variant_Record,
	n_variants: u32,
	commands: [128]Command_Record, // command nodes only
	args: [MAX_PLAN_COMMAND_ARGS]Span,
	envs: [MAX_PLAN_COMMAND_ENV]Command_Env_Span,
	n_args, n_env: u32,
	mode: Plan_Mode,
	effective_limit, effective_width: u32,
	sleeps: [128]u32, // sleep nodes: durationMs
	datas: [128]Data_Record, // data nodes only
	containers: [128]Container_Record, // container nodes only
	records: [128]Records_Record, // records nodes only
	gits: [128]Git_Record, // git nodes only
	plugins: [128]Plugin_Record, // plugin nodes only
	natives: [128]Native_Record,
	social: Social_Record,
	social_x_ids: [100]string,
	social_literal: Span,
	media_ops: [128]Media_Record,
	workflows: [128]Workflow_Record, // workflow nodes only
}

#assert(size_of(Backing) <= 2*1024*1024)

@(private)
backing :: proc(p: ^Plan) -> ^Backing {
	if p == nil {return nil}
	return (^Backing)(rawptr(p^))
}

// Borrow the sole owner until all readers and physical jobs have joined.
release :: proc(p: ^Plan) {
	b := backing(p)
	if b == nil {return}
	p^ = nil
	a := b.allocator
	source,pool := b.source,b.pool
	mem.zero_item(b)
	free(b,a)
	mem.zero_slice(pool)
	delete(pool,a)
	mem.zero_slice(source)
	delete(source,a)
}

@(private)
store_id :: proc(s: ^Schema, token: u32) -> Stored_Id {
	return {token_span(s.tape[token]),locate(s,s.tape[token].start)}
}

@(private)
add_requirements :: proc(p: ^Preparation, b: ^Backing, obj: u32) -> Diagnostic {
	s := &p.schema
	array := lookup_member(s,obj,"requires")
	if array == 0 {return {}}
	for i := array+1; i < s.tape[array].next; i = s.tape[i].next {
		known := false
		for dep in b.deps[:b.n_deps] {
			if material(p.pool,dep.span) == decoded(s,i) {known = true; break}
		}
		if known {continue}
		if b.n_deps == len(b.deps) {
			return {code=.Count_Limit,phase=.Resolution,at=locate(s,s.tape[i].start)}
		}
		b.deps[b.n_deps] = store_id(s,i)
		b.n_deps += 1
	}
	return {}
}

@(private)
lower :: proc(p: ^Preparation, b: ^Backing) -> Diagnostic {
	s, m := &p.schema, &p.merged
	b.workflow = token_span(s.tape[lookup_member(s,0,"id")])
	b.revision, b.instance = p.revision, p.instance
	b.n_params = s.param_count
	for i in 0..<b.n_params {
		b.params[i] = store_id(s,p.param_tokens[i])
		b.param_sizes[i] = p.values[i].size
	}
	for layer in m.order[:m.depth] {
		collect_environment(s,b,s.layers[layer].definition.token)
		if d := add_requirements(p,b,s.layers[layer].definition.token); d.code != .None {return d}
	}
	for row,i in m.nodes.rows[:m.nodes.count] {
		obj := row.decl.token
		b.nodes[i] = store_id(s,lookup_member(s,obj,"id"))
		if node_kind(s,obj) == .Agent {
			role := lookup_member(s,obj,"role")
			b.roles[i] = .Reviewer if role != 0 && decoded(s,role) == "reviewer" else .Assistant
			b.access[i] = node_access(p,row)
			lower_variants(p,b,obj,Node_Index(i))
		}
		if node_kind(s,obj) == .Command {
			b.access[i] = node_access(p,row)
			if d := lower_command(p,b,i,obj); d.code != .None {return d}
		}
		if d := lower_kind(p,b,i,obj); d.code != .None {return d}
		collect_environment(s,b,obj)
		if d := add_requirements(p,b,obj); d.code != .None {return d}
	}
	for row,i in m.steps.rows[:m.steps.count] {
		b.steps[i] = store_id(s,lookup_member(s,row.decl.token,"id"))
	}
	err := resolve_graph(p, &b.graph)
	if err.code == .None {err = check_native_graph(p, b)}
	if err.code == .None {err = check_media_graph(p, b)}
	if err.code != .None {
		codes := [?]Code{.None,.Missing_Entry,.Missing_Node,.Unused_Node,.Missing_Source,.Ambiguous_Route,
		                 .Invalid_Guard,.Missing_Target,.Role_Conflict,.Invalid_Entry,.Unsupported,
		                 .Cycle,.Unreachable,.Projection_Limit,.Invalid_Policy,.Count_Limit}
		d := Diagnostic{code=codes[err.code],phase=.Graph,at=locate(s,err.offset),has_related=err.has_related}
		if err.has_related {d.related = locate(s,err.related)}
		return d
	}
	if d := check_data(p,b); d.code != .None {return d}
	if d := check_git(p,b); d.code != .None {return d}
	if d := check_mixed(p,b); d.code != .None {return d}
	return check_dynamic(b)
}

// The effective level of the final record of one agent node. A derived layer
// replaces a whole node record, so a silent derived node keeps the level of the
// nearest layer that states one for the same agent node. A base that says
// read-only is never widened by silence. The default applies only when no layer
// states a value.
@(private)
node_access :: proc(p: ^Preparation, row: Record) -> agentaccess.Access {
	s, m := &p.schema, &p.merged
	stated := lookup_member(s,row.decl.token,agentaccess.KEY)
	kind := node_kind(s,row.decl.token)
	for k := int(m.depth)-1; k >= 0 && stated == 0; k -= 1 {
		for decl in s.layers[m.order[k]].nodes {
			if decl.id != row.decl.id || node_kind(s,decl.token) != kind {continue}
			stated = lookup_member(s,decl.token,agentaccess.KEY)
			break
		}
	}
	// The schema pass accepted every stated value of every layer.
	access, _ := agentaccess.resolve(decoded(s,stated) if stated != 0 else "", stated != 0)
	return access
}

// Publish only after complete validation. The tape and all temporary borrowed
// strings die here. The retained graph uses dense indices and byte spans only.
compile :: proc(source: []u8, bindings: []Binding, a: mem.Allocator) -> (Plan,Diagnostic) {
	return compile_in_mode(source,bindings,a,.Legacy)
}

// Explicit opt-in. Behaves exactly like compile for every source without a
// window declaration, and additionally accepts the checked window form.
compile_checked :: proc(source: []u8, bindings: []Binding, a: mem.Allocator) -> (Plan,Diagnostic) {
	return compile_in_mode(source,bindings,a,.Checked_Window)
}

// Watched runs use authored defaults and may specify agent step timeouts.
// The window flag selects the same checked window syntax as compile_checked.
compile_watched :: proc(source: []u8, window: bool, a: mem.Allocator) -> (Plan,Diagnostic) {
	return compile_in_mode(source,nil,a,.Checked_Window if window else .Legacy,watched=true)
}

@(private)
compile_in_mode :: proc(source: []u8, bindings: []Binding, a: mem.Allocator, mode: Plan_Mode, effective: ^Effective_Input = nil, watched := false) -> (Plan,Diagnostic) {
	if len(source) > 1048576 {return nil,{code=.Limit,phase=.Syntax}}
	if len(source) == 0 {return nil,{code=.Invalid_Json,phase=.Syntax}}
	if a.procedure == nil {return nil,{code=.Out_Of_Memory,phase=.Syntax}}
	d: Diagnostic
	options: ^lv.Options
	if effective != nil {options = &effective.options}
	p, err := prepare(source,bindings,a,&d,mode == .Checked_Window,options,watched)
	if p == nil {
		if err.phase == .Out_Of_Memory {return nil,{code=.Out_Of_Memory,phase=.Resolution}}
		return nil,d
	}
	defer discard(&p)
	b, alloc_err := new(Backing,a)
	if alloc_err != nil {return nil,{code=.Out_Of_Memory,phase=.Resolution}}
	problem := lower(p,b)
	if problem.code == .None && effective != nil {problem = lower_effective(p, b, effective)}
	if problem.code != .None {
		mem.zero_item(b)
		free(b,a)
		return nil,problem
	}
	b.allocator,b.source,b.pool,b.mode = a,p.schema.source,p.pool,mode
	p.schema.source,p.pool = nil,nil
	return Plan(rawptr(b)),{}
}

export_source :: proc(p: ^Plan, dst: []u8) -> (int,bool) {
	b := backing(p)
	if b == nil {return 0,false}
	if len(dst) < len(b.source) {return len(b.source),false}
	return copy(dst,b.source),true
}

admit :: proc(p: ^Plan, caps: Capabilities) -> Diagnostic {
	b := backing(p)
	if b == nil {return {code=.Internal,phase=.Admission,at=invalid_plan_location()}}
	if len(caps.dependencies) > 64 {
		return {code=.Count_Limit,phase=.Admission,at=external_location(.Caps,-1,false)}
	}
	for id,i in caps.dependencies {
		if !valid_id(id) {return {code=.Invalid_Id,phase=.Admission,at=external_location(.Caps,i,false)}}
		for prior,j in caps.dependencies[:i] {
			if prior == id {
				return {code=.Duplicate_Id,phase=.Admission,at=external_location(.Caps,i,false),
				        related=external_location(.Caps,j,false),has_related=true}
			}
		}
	}
	if transmute(u8)caps.roles & ~u8(7) != 0 {
		loc := Location{root=.Caps}
		push_segment(&loc,"roles")
		return {code=.Usage,phase=.Admission,at=loc}
	}
	for st,i in b.graph.steps[:b.graph.n_steps] {
		if b.roles[st.node] not_in caps.roles {return {code=.Denied,denial=.Role,phase=.Admission,at=b.steps[i].at}}
	}
	for dep in b.deps[:b.n_deps] {
		found := false
		for id in caps.dependencies {
			if material(b.pool,dep.span) == id {found = true; break}
		}
		if !found {return {code=.Denied,denial=.Dependency,phase=.Admission,at=dep.at}}
	}
	if !caps.agent {
		for st,i in b.graph.steps[:b.graph.n_steps] {
			if b.graph.nodes[st.node].kind == .Agent {return {code=.Denied,denial=.Agent,phase=.Admission,at=b.steps[i].at}}
		}
	}
	if !caps.command {
		for st,i in b.graph.steps[:b.graph.n_steps] {
			if b.graph.nodes[st.node].kind == .Command {return {code=.Denied,denial=.Command,phase=.Admission,at=b.steps[i].at}}
		}
	}
	for st,i in b.graph.steps[:b.graph.n_steps] {
		kind := b.graph.nodes[st.node].kind
		if kind_rules(kind).gated && kind not_in caps.kinds {
			return {code=.Denied,denial=.Kind,phase=.Admission,at=b.steps[i].at}
		}
	}
	return admit_dynamic(b,caps)
}
