package flowplan

import "core:mem"
import "core:strings"
import operands "../connectors/wrike/operands"
import reader "../connectors/wrike/reader"
import wrike "../connectors/wrike/spec"

// The shared native table owns the tag and the union injection. All Wrike
// strings below borrow compiled plan storage until release.
Wrike_View :: struct {
	version: u8,
	operation: wrike.ID,
	account: string,
	options: [wrike.Option]string,
	seen: [wrike.Option]bool,
}

@(private)
Wrike_Record :: struct {
	operation: wrike.ID,
	account: Span,
	options: [wrike.Option]Span,
	seen: [wrike.Option]bool,
}

@(private)
wrike_names := #partial [wrike.Option]string{
	.Host = "host", .ID = "id", .Folder = "folderId", .Task = "taskId", .Project = "projectId", .Space = "spaceId",
	.Tenant = "tenant", .Select = "select", .Page_Size = "pageSize", .Cursor = "cursor",
	.Destination = "destination", .Sink_Grant = "sinkGrant", .Title = "title", .Description = "description",
	.Task_Status = "status", .Importance = "importance", .Custom_Status = "customStatusId",
	.Responsible = "responsibleIds", .Follower = "followerIds", .Add_Responsible = "addResponsibleIds",
	.Remove_Responsible = "removeResponsibleIds", .Share = "shareIds", .Add_Share = "addShareIds",
	.Remove_Share = "removeShareIds", .Parent = "parentFolderId", .Group = "groupId", .Confirm_Group = "confirmGroupId",
	.Correlation = "correlation", .Reader = "readerAccount", .Reader_Grant = "readerGrant",
}

wrike_operation :: proc(name: string) -> wrike.ID {
	prefix :: wrike.FAMILY + "."
	if !strings.has_prefix(name, prefix) {return .Invalid}
	return wrike.resolve(name[len(prefix):])
}

@(private)
schema_wrike :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	if !fields(s, obj, {"op", "version", "account", "operands"}, 4, &f) ||
	   !positive(s, f.values[1], wrike.VERSION) || !literal_text(s, f.values[2], 64) {return false}
	if !wrike.account_name(decoded(s, f.values[2])) {return reject(s, f.values[2], .Invalid_Value)}
	op := wrike_operation(decoded(s, f.values[0]))
	if op == .Invalid {return reject(s, f.values[0], .Unsupported)}
	token := f.values[3]
	if s.tape[token].kind != .Object {return reject(s, token, .Wrong_Type)}
	view := Wrike_View{version = wrike.VERSION, operation = op, account = decoded(s, f.values[2])}
	prior: [wrike.Option]u32
	for k := token + 1; k < s.tape[token].next; {
		key := decoded(s, k)
		arg := k + 1
		set := false
		for name, option in wrike_names {
			if name == "" || name != key {continue}
			if view.seen[option] {return reject(s, k, .Duplicate_Key, prior[option])}
			prior[option] = k
			if option == .Description {
				if s.tape[arg].kind != .Text || len(decoded(s, arg)) > MAX_COMMAND_TEXT {
					return reject(s, arg, .Invalid_Text)
				}
			} else if !literal_text(s, arg, MAX_COMMAND_TEXT) {return false}
			view.options[option], view.seen[option], set = decoded(s, arg), true, true
			break
		}
		if !set {return reject(s, k, .Unsupported)}
		k = s.tape[arg].next
	}
	return wrike_view_valid(view) || reject(s, token, .Invalid_Value)
}

@(private)
lower_wrike :: proc(s: ^Schema, obj: u32) -> Wrike_Record {
	token := lookup_member(s, obj, "operands")
	record := Wrike_Record{
		operation = wrike_operation(decoded(s, lookup_member(s, obj, "op"))),
		account = token_span(s.tape[lookup_member(s, obj, "account")]),
	}
	for name, option in wrike_names {
		if name == "" {continue}
		k := lookup_member(s, token, name)
		if k == 0 {continue}
		record.options[option], record.seen[option] = token_span(s.tape[k]), true
	}
	return record
}

@(private)
project_wrike :: proc(b: ^Backing, record: Wrike_Record) -> Wrike_View {
	view := Wrike_View{version = wrike.VERSION, operation = record.operation,
	                   account = material(b.pool, record.account), seen = record.seen}
	for present, option in view.seen {
		if present {view.options[option] = material(b.pool, record.options[option])}
	}
	return view
}

// Reuse the literal CLI grammar. The worker also validates the resource and
// operation-specific field types with the same typed builders as the CLI.
wrike_selection :: proc(v: Wrike_View) -> (wrike.Selection, bool) {
	row := wrike.get(v.operation)
	if v.version != wrike.VERSION || row.role == .Invalid || !wrike.account_name(v.account) {return {}, false}
	args: [2 * len(wrike.Option) + 6]string
	n := copy(args[:], []string{row.name, "--account", v.account, "--grant", row.name})
	for present, option in v.seen {
		if !present {
			if v.options[option] != "" {return {}, false}
			continue
		}
		if len(v.options[option]) > MAX_COMMAND_TEXT || wrike_names[option] == "" || v.options[option] == "" && option != .Description {return {}, false}
		args[n], args[n+1] = wrike.FLAGS[int(option)], v.options[option]
		n += 2
	}
	if row.role != .Reader {
		args[n] = "--plan"
		n += 1
	} else if !wrike_fields_valid(v.options[.Select]) {return {}, false}
	selection, ok := wrike.parse(args[:n])
	return selection, ok && wrike.operand_options_valid(&selection)
}

// Validate untrusted source operands before any profile inspection. A stored
// direct selection is a field list nested in the generated single operation.
wrike_view_valid :: proc(view: Wrike_View) -> bool {
	selection, ok := wrike_selection(view)
	if !ok {return false}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	if selection.mode == .Read {
		request, parsed := operands.direct_request(&selection)
		fields := selection.options[.Select]
		if !parsed {return false}
		document, variables, built := reader.direct(request, fields, a)
		return built && reader.validate({
			document = document, variables = variables, grants = selection.grants, single = true,
		}, selection.options[.Sink_Grant], a)
	}
	effect, parsed := operands.effect_from(&selection, a)
	if !parsed {return false}
	grant := wrike.resolve(selection.options[.Reader_Grant])
	if selection.seen[.Reader_Grant] && grant == .Invalid {return false}
	_, built := operands.build_effect(effect, selection.account, selection.options[.Reader], grant, a)
	return built
}

@(private)
wrike_fields_valid :: proc(fields: string) -> bool {
	depth := 0
	in_string, escaped, comment: bool
	for byte in transmute([]u8)fields {
		if comment {
			comment = byte != '\n' && byte != '\r'
			continue
		}
		if in_string {
			if escaped {escaped = false; continue}
			if byte == '\\' {escaped = true}
			if byte == '"' {in_string = false}
			continue
		}
		switch byte {
		case '#': comment = true
		case '"': in_string = true
		case '{': depth += 1
		case '}':
			if depth == 0 {return false}
			depth -= 1
		}
	}
	return depth == 0 && !in_string && !comment
}

wrike_node :: proc(plan: ^Plan, index: Node_Index) -> (Wrike_View, bool) {
	op, raw, typed := native(plan, index)
	view, ok := raw.(Wrike_View)
	if !typed || op != .Wrike || !ok {return {}, false}
	if _, valid := wrike_selection(view); !valid {return {}, false}
	return view, true
}
