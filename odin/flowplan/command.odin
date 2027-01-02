package flowplan

import sp "../stdoutprojection"

// The command node of noko-plan-2 (docs/migration/noko-command-steps.md
// section 4): its closed schema, lowering and read accessors.

MAX_COMMAND_ARGS :: 64
MAX_COMMAND_ENV  :: 32
MAX_PLAN_COMMAND_ARGS :: 1024
MAX_PLAN_COMMAND_ENV  :: 512
MAX_COMMAND_PATH :: 1023
MAX_COMMAND_TEXT :: 4096
MAX_COMMAND_NAME :: 128
DEFAULT_COMMAND_TIMEOUT_MS :: 120000
MAX_COMMAND_TIMEOUT_MS     :: 7200000

Command_Output :: enum u8 {Stdout, Status, Report}
Command_View :: struct {
	cwd: string,
	args, env: u32,
	timeout_ms: u32,
	output: Command_Output,
	accept_any, repeatable: bool,
}
Command_Env :: struct {name, value, secret: string, is_secret: bool}

@(private)
Command_Env_Span :: struct {name, value: Span, secret: bool}

@(private)
Command_Record :: struct {
	cwd: Span,
	first_arg, n_args, first_env, n_env: u32,
	timeout_ms: u32,
	output: Command_Output,
	accept_any, repeatable: bool,
	tracking: bool,
	paths_from: Span,
	stdout_schema_start, stdout_schema_end: u32,
	root_identity: Workspace_Identity,
	observation_inline_limit: u32,
}

// Nonempty, "." and ".." free components, no NUL. The caller checks the root.
@(private)
clean_components :: proc(path: string) -> bool {
	start := 0
	for i in 0 ..= len(path) {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 {return false}
			continue
		}
		part := path[start:i]
		if part == "" || part == "." || part == ".." {return false}
		start = i + 1
	}
	return true
}

@(private)
environment_name :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > MAX_COMMAND_NAME {return false}
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'A' ..= 'Z', 'a' ..= 'z', '_':
		case '0' ..= '9':
			if i == 0 {return false}
		case: return false
		}
	}
	return true
}

// Names the child may not be given. PATH is allowed: argv[0] is absolute.
@(private)
reserved_child_name :: proc(name: string) -> bool {
	if name == "IFS" {return true}
	for prefix in ([?]string{"NOKO_", "RIELA_", "LD_", "DYLD_"}) {
		if len(name) >= len(prefix) && name[:len(prefix)] == prefix {return true}
	}
	return false
}

@(private)
literal_text :: proc(s: ^Schema, i: u32, limit: int) -> bool {
	if s.tape[i].kind != .Text {return reject(s,i,.Wrong_Type)}
	text := decoded(s,i)
	if len(text) > limit {return reject(s,i,.Invalid_Text)}
	for j in 0 ..< len(text) {
		if text[j] == 0 {return reject(s,i,.Invalid_Text)}
	}
	return true
}

@(private)
schema_command_argv :: proc(s: ^Schema, i: u32) -> bool {
	if s.tape[i].kind != .Array {return reject(s,i,.Wrong_Type)}
	count := 0
	for j := i+1; j < s.tape[i].next; j = s.tape[j].next {
		if count == MAX_COMMAND_ARGS {return reject(s,j,.Count_Limit)}
		if count == 0 {
			if !literal_text(s,j,MAX_COMMAND_PATH) {return false}
			exe := decoded(s,j)
			if len(exe) < 2 || exe[0] != '/' || !clean_components(exe[1:]) {return reject(s,j,.Invalid_Value)}
		} else if s.tape[j].kind == .Object {
			f: Fields
			if !fields(s,j,{"param"},1,&f) || !id_field(s,f.values[0]) {return false}
		} else if !literal_text(s,j,MAX_COMMAND_TEXT) {return false}
		count += 1
	}
	return count > 0 || reject(s,i,.Count_Limit)
}

@(private)
schema_command_env :: proc(s: ^Schema, i: u32) -> bool {
	if s.tape[i].kind != .Array {return reject(s,i,.Wrong_Type)}
	names: [MAX_COMMAND_ENV]u32
	count := 0
	for j := i+1; j < s.tape[i].next; j = s.tape[j].next {
		if count == MAX_COMMAND_ENV {return reject(s,j,.Count_Limit)}
		f: Fields
		if !fields(s,j,{"name","value","secret"},1,&f) {return false}
		name, value, secret := f.values[0], f.values[1], f.values[2]
		if s.tape[name].kind != .Text {return reject(s,name,.Wrong_Type)}
		if !environment_name(decoded(s,name)) || reserved_child_name(decoded(s,name)) {
			return reject(s,name,.Invalid_Value)
		}
		for prior in names[:count] {
			if decoded(s,prior) == decoded(s,name) {return reject(s,name,.Duplicate_Id,prior)}
		}
		names[count] = name
		count += 1
		if value != 0 && secret != 0 {return reject(s,max(value,secret),.Invalid_Value)}
		if secret != 0 {
			if s.tape[secret].kind != .Text {return reject(s,secret,.Wrong_Type)}
			if !environment_name(decoded(s,secret)) {return reject(s,secret,.Invalid_Value)}
		} else {
			if !required(s,j,value,"value") || !literal_text(s,value,MAX_COMMAND_TEXT) {return false}
		}
	}
	return true
}

@(private)
schema_boolean :: proc(s: ^Schema, i: u32) -> bool {
	kind := s.tape[i].kind
	return kind == .True || kind == .False || reject(s,i,.Wrong_Type)
}

@(private)
schema_command :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s,i,{"argv","output","cwd","env","timeoutMs","accept","repeatable","changeTracking","stdoutSchema"},2,&f) {return false}
	argv, output, cwd, env := f.values[0], f.values[1], f.values[2], f.values[3]
	timeout, accept, repeatable := f.values[4], f.values[5], f.values[6]
	if !schema_command_argv(s,argv) || !choice(s,output,{"stdout","status","report"}) {return false}
	if cwd != 0 {
		if !literal_text(s,cwd,MAX_COMMAND_PATH) {return false}
		path := decoded(s,cwd)
		if len(path) == 0 || path[0] == '/' || !clean_components(path) {return reject(s,cwd,.Invalid_Value)}
	}
	if env != 0 && !schema_command_env(s,env) {return false}
	if timeout != 0 && !positive(s,timeout,MAX_COMMAND_TIMEOUT_MS) {return false}
	if accept != 0 {
		if !choice(s,accept,{"success","any"}) {return false}
		if decoded(s,accept) == "any" && decoded(s,output) == "stdout" {return reject(s,accept,.Invalid_Value)}
	}
	if repeatable != 0 && !schema_boolean(s,repeatable) {return false}
	if f.values[7] != 0 && !schema_change_tracking(s,f.values[7]) {return false}
	schema := f.values[8]
	if schema == 0 {return true}
	if decoded(s,output) != "stdout" || (accept != 0 && decoded(s,accept) != "success") {
		return reject(s,schema,.Invalid_Value)
	}
	t := s.tape[schema]
	if t.kind != .Object {return reject(s,schema,.Wrong_Type)}
	if s.stdout_schema_scratch == nil {return reject(s,schema,.Invalid_Value)}
	status, at := sp.preflight(string(s.source[t.start:t.end]), s.stdout_schema_scratch)
	if status == .Success {return true}
	token := schema
	offset := t.start + u32(at)
	for j := schema+1; j < t.next && s.tape[j].start <= offset; j += 1 {token = j}
	return reject(s,token,.Invalid_Value)
}

// Copies the final record of one command node into the flat plan-owned tables.
@(private)
lower_command :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) -> Diagnostic {
	s := &p.schema
	command := lookup_member(s,obj,"command")
	record := &b.commands[node]
	record.timeout_ms = DEFAULT_COMMAND_TIMEOUT_MS
	if timeout := lookup_member(s,command,"timeoutMs"); timeout != 0 {record.timeout_ms = validated_uint(s,timeout)}
	switch decoded(s,lookup_member(s,command,"output")) {
	case "stdout": record.output = .Stdout
	case "status": record.output = .Status
	case "report": record.output = .Report
	}
	if accept := lookup_member(s,command,"accept"); accept != 0 {record.accept_any = decoded(s,accept) == "any"}
	if repeatable := lookup_member(s,command,"repeatable"); repeatable != 0 {
		record.repeatable = s.tape[repeatable].kind == .True
	}
	if cwd := lookup_member(s,command,"cwd"); cwd != 0 {record.cwd = token_span(s.tape[cwd])}
	argv := lookup_member(s,command,"argv")
	record.first_arg = b.n_args
	for j := argv+1; j < s.tape[argv].next; j = s.tape[j].next {
		if b.n_args == MAX_PLAN_COMMAND_ARGS {return {code=.Count_Limit,phase=.Resolution,at=locate(s,s.tape[j].start)}}
		b.args[b.n_args] = resolved_text(p,j)
		b.n_args += 1
		record.n_args += 1
	}
	if tracking := lookup_member(s,command,"changeTracking"); tracking != 0 {
		lower_change_tracking(s,record,tracking)
	}
	if schema := lookup_member(s,command,"stdoutSchema"); schema != 0 {
		record.stdout_schema_start, record.stdout_schema_end = s.tape[schema].start, s.tape[schema].end
	}
	env := lookup_member(s,command,"env")
	record.first_env = b.n_env
	if env == 0 {return {}}
	for j := env+1; j < s.tape[env].next; j = s.tape[j].next {
		if b.n_env == MAX_PLAN_COMMAND_ENV {return {code=.Count_Limit,phase=.Resolution,at=locate(s,s.tape[j].start)}}
		row := &b.envs[b.n_env]
		row.name = token_span(s.tape[lookup_member(s,j,"name")])
		secret := lookup_member(s,j,"secret")
		row.secret = secret != 0
		row.value = token_span(s.tape[secret if secret != 0 else lookup_member(s,j,"value")])
		b.n_env += 1
		record.n_env += 1
	}
	return {}
}

@(private)
command_record :: proc(p: ^Plan, i: Node_Index) -> (^Backing, ^Command_Record) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes || b.graph.nodes[i].kind != .Command {return nil, nil}
	return b, &b.commands[i]
}

command :: proc(p: ^Plan, i: Node_Index) -> (Command_View, bool) {
	b, r := command_record(p,i)
	if r == nil {return {}, false}
	return {material(b.pool,r.cwd), r.n_args, r.n_env, r.timeout_ms, r.output, r.accept_any, r.repeatable}, true
}

command_arg :: proc(p: ^Plan, i: Node_Index, k: u32) -> (string, bool) {
	b, r := command_record(p,i)
	if r == nil || k >= r.n_args {return "", false}
	return material(b.pool,b.args[r.first_arg+k]), true
}

command_env :: proc(p: ^Plan, i: Node_Index, k: u32) -> (Command_Env, bool) {
	b, r := command_record(p,i)
	if r == nil || k >= r.n_env {return {}, false}
	row := b.envs[r.first_env+k]
	name, value := material(b.pool,row.name), material(b.pool,row.value)
	if row.secret {return {name = name, secret = value, is_secret = true}, true}
	return {name = name, value = value}, true
}

// Borrows the exact authored schema bytes through release of the plan.
command_stdout_schema :: proc(p: ^Plan, i: Node_Index) -> (string, bool) {
	b, r := command_record(p,i)
	if r == nil {return "", false}
	start, end := r.stdout_schema_start, r.stdout_schema_end
	if start == 0 && end == 0 {return "", true}
	if start >= end || int(end) > len(b.source) {return "", false}
	return string(b.source[start:end]), true
}
