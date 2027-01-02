package flowplan

import ga "../connectors/googleanalytics/spec"

googleanalytics_workflow_lookup :: proc(local: string) -> Social_Row {
	return googleanalytics_workflow_row(ga.resolve(local))
}

googleanalytics_workflow_row :: proc(id: ga.ID) -> Social_Row {
	row := ga.get(id)
	if !row.supported do return {}
	return {u16(row.id), row.name, .Required if row.effect != .Read else .None}
}

// Text and raw operands borrow the compiler's source and decoded string pool.
googleanalytics_workflow_decode :: proc(id: ga.ID, value: Social_Literal) -> (ga.Operands, bool) {
	row := ga.get(id)
	if !row.supported || social_literal_kind(value) != .Object do return nil, false
	if social_literal_len(value) > len(row.arguments)+1 do return nil, false
	args: ga.Arguments
	selected := false
	member: Social_Literal
	for {
		key, child, found := social_literal_next(value, member)
		if !found do break
		member = child
		if key == "select" {
			text, valid := social_literal_text(child)
			if selected || !valid || text == "" do return nil, false
			selected = true
			args.select = ga.Selection(text)
			continue
		}
		matched := false
		for desc in row.arguments {
			if key != desc.name do continue
			field, ok := googleanalytics_workflow_argument(desc, child)
			if !ok || int(args.count) == len(args.args) do return nil, false
			args.args[args.count] = {key, field}
			args.count += 1
			matched = true
			break
		}
		if !matched do return nil, false
	}
	operands := ga.pack(id, args)
	if ga.validate(id, operands) != .Ok do return nil, false
	return operands, true
}

@(private)
googleanalytics_workflow_argument :: proc(arg: ga.Argument, val: Social_Literal) -> (ga.Value, bool) {
	kind := social_literal_kind(val)
	switch arg.kind {
	case .Resource, .Text:
		if text, ok := social_literal_text(val); ok do return text, true
	case .Flag:
		if flag, ok := social_literal_bool(val); ok do return flag, true
	case .Json:
		if kind == .Object do return ga.JSON(social_literal_raw(val)), true
	case .Texts:
		if kind == .Array do return ga.Texts(social_literal_raw(val)), true
	case .Page:
		if kind != .Object do return nil, false
		page: ga.Page
		if social_literal_len(val) > 2 do return nil, false
		member: Social_Literal
		for {
			key, child, found := social_literal_next(val, member)
			if !found do break
			member = child
			switch key {
			case "pageSize":
				n, ok := social_literal_uint(child, u64(max(u16)))
				if !ok || n == 0 || page.size != 0 do return nil, false
				page.size = u16(n)
			case "nextPageToken":
				token, ok := social_literal_text(child)
				if !ok || token == "" || page.token != "" do return nil, false
				page.token = token
			case: return nil, false
			}
		}
		return page, true
	}
	return nil, false
}
