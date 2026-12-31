package flowplan

import "core:strings"
import x "../connectors/x/spec"

x_workflow_lookup :: proc(local: string) -> Social_Row {
	return x_workflow_row(x.resolve(local))
}

x_workflow_row :: proc(id: x.ID) -> Social_Row {
	row := x.get(id)
	if !x.routable(id) || row.effect == .Stream {return {}}
	return {id = u16(id), name = row.name, approval = row.effect == .Write}
}

// The literal decoder passes checked borrowed values here after field
// collection. This function is allocation-free and rejects forged operands.
x_workflow_operands :: proc(id: x.ID, values: [x.MAX_ARGS]x.Value, selection: x.Selection,
                            timeout_ms: u32, correlation: string) -> (x.Operands, bool) {
	if x_workflow_row(id).id == 0 {return {}, false}
	o := x.Operands{id = id, args = x.arguments(id, values), select_fields = selection, timeout_ms = timeout_ms, correlation = correlation}
	if !x.v1_operands(&o) {return {}, false}
	return o, true
}

// The currently saved X operations take at most one ID list. Its slice
// borrows the compiler's scratch array or the final plan's inline backing.
@(private)
x_workflow_decode :: proc(id: x.ID, object: Social_Literal, ids: ^[100]string) -> (x.Operands, bool) {
	row := x.get(id)
	values: [x.MAX_ARGS]x.Value
	selection: x.Selection
	timeout: u64 = 30000
	correlation: string
	member: Social_Literal
	for {
		key, next, found := social_literal_next(object, member)
		if !found {break}
		member = next
		ok: bool
		switch key {
		case "select":
			text, valid := social_literal_text(member)
			if !valid || len(text) > 4096 {return {}, false}
			for rest := text; true; {
				field, separator, tail := strings.partition(rest, ",")
				if field == "" || int(selection.count) == len(selection.fields) {return {}, false}
				selection.fields[selection.count] = field
				selection.count += 1
				if separator == "" {break}
				rest = tail
			}
		case "timeoutMs":
			timeout, ok = social_literal_uint(member, 600000)
			if !ok {return {}, false}
		case "correlation":
			correlation, ok = social_literal_text(member)
			if !ok || correlation == "" {return {}, false}
		case:
			index := x.parameter_index(id, key)
			if index < 0 || index >= len(values) {return {}, false}
			switch row.parameters[index].kind {
			case .Text, .ID, .Path, .Conversation, .Cursor, .JSON:
				text, valid := social_literal_text(member)
				if !valid {return {}, false}
				if row.parameters[index].kind == .JSON {values[index] = x.Raw_JSON(text)} else {values[index] = text}
			case .Bool:
				value, valid := social_literal_bool(member)
				if !valid {return {}, false}
				values[index] = value
			case .Int:
				value, valid := social_literal_uint(member, max(u64))
				if !valid {return {}, false}
				values[index] = value
			case .IDs:
				if social_literal_kind(member) != .Array || ids[0] != "" {return {}, false}
				count := 0
				item: Social_Literal
				for {
					_, next_item, present := social_literal_next(member, item)
					if !present {break}
					item = next_item
					if count == len(ids) {return {}, false}
					ids[count], ok = social_literal_text(item)
					if !ok || ids[count] == "" {return {}, false}
					count += 1
				}
				values[index] = ids[:count]
			case .Invalid, .File, .Local_Input, .Attachments:
				return {}, false
			}
		}
	}
	return x_workflow_operands(id, values, selection, u32(timeout), correlation)
}
