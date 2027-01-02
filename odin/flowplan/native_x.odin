package flowplan

import "core:strings"
import x "../connectors/x/spec"

x_workflow_lookup :: proc(local: string) -> Social_Row {
	return x_workflow_row(x.resolve(local))
}

x_workflow_row :: proc(id: x.ID) -> Social_Row {
	row := x.get(id)
	if !x.routable(id) {return {}}
	approval := Approval_Mode.None
	if row.effect == .Write || row.effect == .Upload {approval = .Required}
	if id == .collect || id == .digest || id == .update_stream_rules {approval = .By_Operands}
	return {u16(id), row.name, approval}
}

// The literal decoder passes checked borrowed values here after field
// collection. This function is allocation-free and rejects forged operands.
x_workflow_operands :: proc(id: x.ID, values: [x.MAX_ARGS]x.Value, selection: x.Selection,
                            timeout_ms: u32, correlation: string) -> (x.Operands, bool) {
	if x_workflow_row(id).id == 0 {return {}, false}
	o := x.Operands{id = id, args = x.arguments(id, values), select_fields = selection, timeout_ms = timeout_ms, correlation = correlation}
	if _, valid := x.effective(&o); !valid {return {}, false}
	return o, true
}

// Backing lives at a stable address in the compiler and in the final plan.
@(private)
X_Backing :: struct {
	ids: [100]string,
	attachments: [x.MAX_ATTACHMENTS]x.Attachment,
	projection: [x.MAX_PROJECTION_FIELDS]x.Projection_Field,
	memory: [16]x.File_Ref,
}

@(private)
x_workflow_decode :: proc(id: x.ID, object: Social_Literal, backing: ^X_Backing) -> (x.Operands, x.Choices, string, x.File_Ref, []x.File_Ref, bool) {
	row := x.get(id)
	values: [x.MAX_ARGS]x.Value
	selection: x.Selection
	timeout: u64 = 30000
	correlation, output: string
	local: x.Local_Input
	attachments: x.Attachments
	projection: x.Projection
	local_mode: x.Local_Mode
	protected_input: x.File_Ref
	memory: []x.File_Ref
	origin, credential: Maybe(string)
	member: Social_Literal
	for {
		key, next, found := social_literal_next(object, member)
		if !found {break}
		member = next
		ok: bool
		switch key {
		case "origin", "credential":
			text, valid := social_literal_text(member)
			if !valid {return {}, {}, "", {}, nil, false}
			if key == "origin" {origin = text} else {credential = text}
		case "output":
			output, ok = social_literal_text(member)
			if !ok || !x.absolute_input_path(output) {return {}, {}, "", {}, nil, false}
		case "input":
			if id != .send_encrypted_chat_message {
				index := x.parameter_index(id, "input")
				if index < 0 || row.parameters[index].kind != .Local_Input {return {}, {}, "", {}, nil, false}
				if _, present := social_literal_member(member, "path"); present {
					ref, valid := social_literal_file(member, x.MAX_LOCAL_INPUT)
					if !valid {return {}, {}, "", {}, nil, false}
					local.source = x.File_Ref{ref.path, ref.length, ref.sha256}
				} else {
					mode, valid := x_saved_mode(id, member, false)
					if !valid {return {}, {}, "", {}, nil, false}
					local = {x.Inline_Local_Input(social_literal_raw(member)), mode}
				}
				continue
			}
			ref, valid := social_literal_file(member, x.MAX_DOCUMENT)
			if !valid {return {}, {}, "", {}, nil, false}
			protected_input = {ref.path, ref.length, ref.sha256}
		case "memoryParts":
			if id != .posts && id != .search_posts && id != .following_timeline ||
			   social_literal_kind(member) != .Array {return {}, {}, "", {}, nil, false}
			count := 0
			part: Social_Literal
			for {
				_, next_part, part_found := social_literal_next(member, part)
				if !part_found {break}
				part = next_part
				if count == len(backing.memory) {return {}, {}, "", {}, nil, false}
				ref, valid := social_literal_file(part, 80_000)
				if !valid || ref.length == 0 || ref.sha256 == {} || !x.absolute_input_path(ref.path) {
					return {}, {}, "", {}, nil, false
				}
				for prior in backing.memory[:count] {
					if prior.path == ref.path {return {}, {}, "", {}, nil, false}
				}
				backing.memory[count] = {ref.path, ref.length, ref.sha256}
				count += 1
			}
			if count == 0 {return {}, {}, "", {}, nil, false}
			memory = backing.memory[:count]
		case "rootAlias":
			projection.root_alias, ok = social_literal_text(member)
			if !ok || projection.root_alias == "" {return {}, {}, "", {}, nil, false}
		case "inputMode":
			local_mode, ok = x_saved_mode(id, member, true)
			if !ok {return {}, {}, "", {}, nil, false}
		case "select":
			if social_literal_kind(member) == .Object {
				count := 0
				if !x_saved_projection(member, &backing.projection, &count, 0, 1) {return {}, {}, "", {}, nil, false}
				projection.fields = backing.projection[:count]
				continue
			}
			text, valid := social_literal_text(member)
			if !valid || len(text) > 4096 {return {}, {}, "", {}, nil, false}
			for rest := text; true; {
				field, separator, tail := strings.partition(rest, ",")
				if field == "" || int(selection.count) == len(selection.fields) {return {}, {}, "", {}, nil, false}
				selection.fields[selection.count] = field
				selection.count += 1
				if separator == "" {break}
				rest = tail
			}
		case "timeoutMs":
			timeout, ok = social_literal_uint(member, 600000)
			if !ok {return {}, {}, "", {}, nil, false}
		case "correlation":
			correlation, ok = social_literal_text(member)
			if !ok || correlation == "" {return {}, {}, "", {}, nil, false}
		case:
			index := x.parameter_index(id, key)
			if index < 0 || index >= len(values) {return {}, {}, "", {}, nil, false}
			switch row.parameters[index].kind {
			case .Text, .ID, .Path, .Conversation, .Cursor, .JSON:
				text, valid := social_literal_text(member)
				if !valid {return {}, {}, "", {}, nil, false}
				parameter := row.parameters[index]
				if parameter.kind == .JSON {
					values[index] = x.Raw_JSON(text)
				} else if id >= .hide_reply && id <= .initialize_chat_group && parameter.kind == .Text && !parameter.required {
					normalized := strings.trim_space(text)
					if normalized != "" {values[index] = normalized}
				} else {values[index] = text}
			case .Bool:
				value, valid := social_literal_bool(member)
				if !valid {return {}, {}, "", {}, nil, false}
				values[index] = value
			case .Int:
				value, valid := social_literal_uint(member, max(u64))
				if !valid {return {}, {}, "", {}, nil, false}
				values[index] = value
			case .IDs:
				if social_literal_kind(member) != .Array || backing.ids[0] != "" {return {}, {}, "", {}, nil, false}
				count := 0
				item: Social_Literal
				for {
					_, next_item, present := social_literal_next(member, item)
					if !present {break}
					item = next_item
					if count == len(backing.ids) {return {}, {}, "", {}, nil, false}
					backing.ids[count], ok = social_literal_text(item)
					if !ok || backing.ids[count] == "" {return {}, {}, "", {}, nil, false}
					count += 1
				}
				values[index] = backing.ids[:count]
			case .File:
				ref, valid := social_literal_file(member, x.MAX_FILE_BYTES)
				if !valid {return {}, {}, "", {}, nil, false}
				values[index] = x.File_Ref{ref.path, ref.length, ref.sha256}
			case .Attachments:
				attachments, ok = x_saved_attachments(member, &backing.attachments)
				if !ok {return {}, {}, "", {}, nil, false}
			case .Local_Input, .Invalid: return {}, {}, "", {}, nil, false
			}
		}
	}
	if _, pinned := local.source.(x.File_Ref); pinned {
		if local_mode == nil {return {}, {}, "", {}, nil, false}
		local.mode = local_mode
	} else if local_mode != nil {return {}, {}, "", {}, nil, false}
	if id == .send_encrypted_chat_message {
		if protected_input == {} {return {}, {}, "", {}, nil, false}
		for value in values {if value != nil {return {}, {}, "", {}, nil, false}}
		values = {0 = string("synthetic"), 1 = string("synthetic"), 2 = string("YQ==")}
	}
	if projection.fields != nil && projection.root_alias == "" && (row.effect == .Write || row.effect == .Upload) {
		projection.root_alias = row.root
	}
	o := x.Operands{id = id, args = x.arguments(id, values), select_fields = selection,
		timeout_ms = u32(timeout), correlation = correlation, projection = projection, local = local, attachments = attachments}
	_, valid := x.effective(&o)
	choices, selected := x.decode_choices(id, origin, credential)
	if !choices.has_origin && !choices.has_credential {choices = {}}
	return o, choices, output, protected_input, memory, valid && selected
}

@(private)
x_saved_projection :: proc(tree: Social_Literal, storage: ^[x.MAX_PROJECTION_FIELDS]x.Projection_Field,
                            used: ^int, parent: u16, depth: int) -> bool {
	if social_literal_kind(tree) != .Object || depth > x.MAX_PROJECTION_DEPTH {return false}
	prior: Social_Literal
	first := used^
	for {
		field, child, found := social_literal_next(tree, prior)
		if !found {return used^ > first}
		prior = child
		if used^ == len(storage) {return false}
		storage[used^] = {field, "", parent}
		used^ += 1
		if social_literal_kind(child) == .Object {
			if !x_saved_projection(child, storage, used, u16(used^), depth+1) {return false}
		} else {
			value, valid := social_literal_bool(child)
			if !valid || !value {return false}
		}
	}
}

@(private)
x_saved_attachments :: proc(array: Social_Literal, storage: ^[x.MAX_ATTACHMENTS]x.Attachment) -> (x.Attachments, bool) {
	if social_literal_kind(array) != .Array {return nil, false}
	count := 0
	prior: Social_Literal
	for {
		_, child, found := social_literal_next(array, prior)
		if !found {return x.Attachments(storage[:count]), count != 0}
		prior = child
		if count == len(storage) || social_literal_kind(child) != .Object {return nil, false}
		item: x.Attachment
		field: Social_Literal
		for {
			name, next, present := social_literal_next(child, field)
			if !present {break}
			field = next
			switch name {
			case "kind":
				kind, valid := social_literal_text(field)
				if !valid {return nil, false}
				switch kind {
				case "image": item.kind = .Image
				case "gif": item.kind = .GIF
				case "video": item.kind = .Video
				case: return nil, false
				}
			case "filePath":
				ref, ok := social_literal_file(field, x.MAX_FILE_BYTES)
				if !ok {return nil, false}
				item.ref = {ref.path, ref.length, ref.sha256}
			case "altText":
				alt, ok := social_literal_text(field)
				if !ok {return nil, false}
				item.alt = alt
			case: return nil, false
			}
		}
		storage[count] = item
		count += 1
	}
}

@(private)
x_saved_mode :: proc(id: x.ID, input: Social_Literal, pinned: bool) -> (x.Local_Mode, bool) {
	if id == .digest {
		value := input
		if !pinned {
			found: bool
			value, found = social_literal_member(input, "operation")
			if !found {return nil, false}
		}
		text, good := social_literal_text(value)
		action := x.resolve_digest_action(strings.trim_space(text))
		return action, good && action != .Invalid
	}
	if id != .collect || social_literal_kind(input) != .Object {return nil, false}
	mode := x.Collect_Input_Mode{mode = .Author}
	if pinned {
		literal, found := social_literal_member(input, "mode")
		mode_text, valid := social_literal_text(literal)
		if !found || !valid {return nil, false}
		switch mode_text {
		case "author":
		case "lookup": mode.mode = .Lookup
		case "empty-lookup": mode.mode, mode.empty_lookup = .Lookup, true
		case: return nil, false
		}
	} else {
		options, exists := social_literal_member(input, "options")
		if !exists || social_literal_kind(options) != .Object {return nil, false}
		if literal, found := social_literal_member(options, "mode"); found {
			text, valid := social_literal_text(literal)
			if !valid || text != "lookup" {return nil, false}
			mode.mode = .Lookup
			ids, present := social_literal_member(options, "ids")
			if !present || social_literal_kind(ids) != .Array {return nil, false}
			mode.empty_lookup = social_literal_len(ids) == 0
		}
	}
	for key in ([2]string{"userCache", "usageCache"}) {
		member, present := social_literal_member(input, key)
		if !present {continue}
		flag, valid := social_literal_bool(member)
		if !valid {return nil, false}
		if key == "userCache" {mode.user_cache = flag} else {mode.usage_cache = flag}
	}
	if pinned {
		member: Social_Literal
		for {
			key, next, found := social_literal_next(input, member)
			if !found {break}
			member = next
			if key != "mode" && key != "userCache" && key != "usageCache" {return nil, false}
		}
	}
	return mode, true
}
