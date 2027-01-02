package flowplan

import "core:fmt"

Code :: enum u8 {
	None, Limit, Invalid_Json, Out_Of_Memory, Unsupported, Wrong_Type,
	Duplicate_Key, Missing_Field, Invalid_Id, Invalid_Text, Invalid_Value,
	Count_Limit, Duplicate_Id, Missing_Parent, Inheritance_Cycle, Unused_Base,
	Duplicate_Binding, Unknown_Binding, Missing_Binding, Missing_Parameter,
	Missing_Entry, Missing_Node, Unused_Node, Missing_Source, Ambiguous_Route,
	Invalid_Guard, Missing_Target, Role_Conflict, Invalid_Entry, Cycle,
	Unreachable, Projection_Limit, Invalid_Policy, Internal, Usage, Denied,
	// A granted route cannot express a node's access level. Appended.
	Unsupported_Access,
}

Phase :: enum u8 {None, Syntax, Schema, Resolution, Graph, Admission, Execution}
Root :: enum u8 {Source, Bindings, Caps, Config}

Segment :: struct {
	field: string, // static schema spelling only, empty denotes an index
	index: u32,
}

Location :: struct {
	root: Root,
	offset: u32,
	segments: [130]Segment,
	count: u32,
}

Denial :: enum u8 {None, Role, Dependency, Agent, Command, Kind, Dynamic_Items}

Diagnostic :: struct {
	denial: Denial,
	code: Code,
	phase: Phase,
	at, related: Location,
	has_related: bool,
}

@(private)
invalid_plan_location :: proc() -> (loc: Location) {
	loc.root = .Config
	push_segment(&loc, "plan")
	return
}

@(private)
push_segment :: proc(loc: ^Location, field: string, index: u32 = 0) {
	assert(loc.count < len(loc.segments))
	loc.segments[loc.count] = {field,index}
	loc.count += 1
}

@(private)
safe_field :: proc(key: string) -> string {
	for name in ([?]string{
		"format","id","entryStepId","nodes","steps","transitions","extends","parameters","requires","bases",
		"maxIssues","name","type","default","nodeId","input","failurePolicy","kind","placement","role","text",
		"param","value","fromStepId","target","toStepId","equals","otherwise","targetStepId","joinStepId",
		"fanoutDecl","items","concurrency","window","question","item","prompt","response","required",
		"agentSandbox","command","argv","cwd","env","timeoutMs","output","accept","repeatable","secret",
		"sleep","durationMs","data","op","config","inputAs",
		"allowCommit", "allowPush", "commitMessageTemplate", "committedFilesTemplate", "container", "cpuMax", "expectedCommitHashTemplate",
		"git", "image", "integrityDigest", "itemsFrom", "memoryMaxMb", "mode", "mountPath", "networkPolicy", "parameter", "pidsMax", "plugin", "profile",
		"records", "resources", "runtime", "version", "workflow", "workspace", "writeOwnership",
	}) {
		if name == key {return name}
	}
	return ""
}

// Descend through retained token ranges. Unknown keys are reported by
// ordinal. Never retain a borrowed key or value in a failed compilation.
@(private)
locate :: proc(s: ^Schema, offset: u32, missing: string = "", unknown: bool = false) -> (loc: Location) {
	loc.offset = offset
	i: u32
	for i < u32(len(s.tape)) {
		parent := s.tape[i]
		if parent.start >= offset || parent.kind != .Object && parent.kind != .Array {break}
		next := i
		ordinal: u32
		for j := i+1; j < parent.next; {
			value := j
			if parent.kind == .Object {value += 1}
			if s.tape[j].start <= offset && offset < s.tape[value].end {
				if parent.kind == .Object {
					field := safe_field(decoded(s,j))
					if field == "" || unknown && offset == s.tape[j].start {
						push_segment(&loc,"member")
						push_segment(&loc,"",ordinal)
					} else {push_segment(&loc,field)}
				} else {push_segment(&loc,"",ordinal)}
				next = value
				break
			}
			ordinal += 1
			j = s.tape[value].next
		}
		if next == i {break}
		i = next
	}
	if missing != "" {push_segment(&loc,missing)}
	return
}

@(private)
external_location :: proc(root: Root, index: int, value: bool) -> (loc: Location) {
	loc.root = root
	if root == .Caps {push_segment(&loc,"dependencies")}
	if index >= 0 {
		push_segment(&loc,"",u32(index))
		if root == .Bindings {push_segment(&loc,"value" if value else "name")}
	}
	return
}

@(private)
prepare_diagnostic :: proc(p: ^Preparation, e: Prepare_Error) -> (d: Diagnostic) {
	s := &p.schema
	switch e.phase {
	case .None: return {}
	case .Limit: return {phase=.Syntax,code=.Limit}
	case .Invalid_Json: return {phase=.Syntax,code=.Invalid_Json}
	case .Out_Of_Memory: return {phase=.Resolution,code=.Out_Of_Memory}
	case .Syntax:
		d.phase = .Syntax
		d.code = .Limit if e.syntax.code == .Limit else .Invalid_Json
		d.at.offset = u32(e.syntax.at)
		for i in 0..<e.syntax.depth {
			pos := e.syntax.path[i]
			if pos.object {push_segment(&d.at,"member")}
			push_segment(&d.at,"",pos.ordinal)
		}
	case .Schema:
		err := e.schema
		d.phase = .Schema
		codes := [?]Code{.None,.Unsupported,.Wrong_Type,.Duplicate_Key,.Missing_Field,.Invalid_Id,
		                  .Invalid_Text,.Invalid_Value,.Count_Limit,.Duplicate_Id}
		d.code = codes[err.code]
		d.at = locate(s,err.offset,err.missing,err.code == .Unsupported)
		d.has_related = err.related != 0
		if d.has_related {d.related = locate(s,s.tape[err.related].start)}
	case .Merge:
		err := e.merge
		d.phase = .Resolution
		codes := [?]Code{.None,.Count_Limit,.Duplicate_Id,.Missing_Parent,.Inheritance_Cycle,.Unused_Base,.Missing_Field}
		d.code = codes[err.code]
		field := ""
		if err.at.offset == s.tape[0].end-1 {
			names := [?]string{"id","extends","entryStepId","nodes","steps","transitions"}
			field = names[err.at.member]
		}
		d.at = locate(s,err.at.offset,field)
		d.has_related = err.has_related
		if d.has_related {d.related = locate(s,err.related.offset)}
	case .Binding:
		err := e.binding
		d.phase = .Resolution
		codes := [?]Code{.None,.Count_Limit,.Limit,.Invalid_Id,.Duplicate_Id,.Duplicate_Binding,
		                  .Unknown_Binding,.Invalid_Text,.Missing_Binding}
		d.code = codes[err.code]
		if err.code == .Duplicate_Id || err.code == .Missing_Binding {
			d.at = locate(s,e.offset)
			if err.code == .Duplicate_Id {d.related,d.has_related = locate(s,e.related_offset),true}
		} else {
			d.at = external_location(.Bindings,-1 if err.code == .Count_Limit else err.index,err.value)
			if err.code == .Duplicate_Binding {d.related,d.has_related = external_location(.Bindings,err.related,false),true}
		}
	case .Missing_Parameter:
		d.phase,d.code,d.at = .Resolution,.Missing_Parameter,locate(s,e.offset)
	}
	return
}

// Format only trusted enum names and schema field spellings. The staging
// buffer makes short destinations and invalid externally-constructed values
// fail without modifying the destination or allocating.
format_diagnostic :: proc(d: Diagnostic, dst: []u8) -> (int, bool) {
 if int(d.code) > int(Code.Unsupported_Access) || int(d.phase) > int(Phase.Execution) || int(d.denial) > int(Denial.Dynamic_Items) {return 0, false}
 buf: [8192]u8
 n := len(fmt.bprintf(buf[:], "%v %v %v ", d.phase, d.code, d.denial))
 ok: bool
 n, ok = format_location(d.at, buf[:], n)
 if !ok {return 0, false}
 if d.has_related {
  if n + 9 > len(buf) {return 0, false}
  n += copy(buf[n:], transmute([]u8)string(" related="))
  n, ok = format_location(d.related, buf[:], n)
  if !ok {return 0, false}
 }
 if len(dst) < n {return 0, false}
 copy(dst, buf[:n])
 return n, true
}

@(private)
format_location :: proc(loc: Location, buf: []u8, start: int) -> (int, bool) {
 n := start
 if int(loc.root) > int(Root.Config) || loc.count > len(loc.segments) {return 0, false}
 roots := [?]string{"$", "bindings", "caps", "config"}
 root := roots[loc.root]
 if len(buf)-n < len(root) {return 0, false}
 n += copy(buf[n:], transmute([]u8)root)
 for i in 0..<loc.count {
  segment := loc.segments[i]
  if segment.field == "" {
   number: [16]u8
   text := fmt.bprintf(number[:], "[%d]", segment.index)
   if len(buf)-n < len(text) {return 0, false}
   n += copy(buf[n:], transmute([]u8)text)
  } else {
   field := safe_field(segment.field)
   if field == "" {
    for allowed in ([?]string{"member", "dependencies", "roles", "plan", "driver", "start", "join", "now_ms", "run_id", "deadline_ms", "max_steps", "grant"}) {
     if segment.field == allowed {field = allowed; break}
    }
   }
   if field == "" || len(buf)-n < 1+len(field) {return 0, false}
   buf[n] = '.'; n += 1
   n += copy(buf[n:], transmute([]u8)field)
  }
 }
 number: [32]u8
 text := fmt.bprintf(number[:], "@%d", loc.offset)
 if len(buf)-n < len(text) {return 0, false}
 n += copy(buf[n:], transmute([]u8)text)
 return n, true
}
