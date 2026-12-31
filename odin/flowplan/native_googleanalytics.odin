package flowplan

import "core:strconv"
import ga "../connectors/googleanalytics/spec"

googleanalytics_workflow_lookup :: proc(local: string) -> Social_Row {
	return googleanalytics_workflow_row(ga.resolve(local))
}

googleanalytics_workflow_row :: proc(id: ga.ID) -> Social_Row {
	row := ga.get(id)
	if !row.supported do return {}
	return {u16(row.id), row.name, row.effect != .Read}
}

// The compiler installs this accessor over its private checked literal cursor.
// A returned text value and raw span must borrow the compiled plan. A false
// return terminates traversal only when the queried index equals the count.
Google_Analytics_Literal_Access :: struct {
	kind: proc(Social_Literal) -> Social_Literal_Kind,
	length: proc(Social_Literal) -> int,
	member: proc(Social_Literal, int) -> (string, Social_Literal, bool),
	text: proc(Social_Literal) -> string,
	raw: proc(Social_Literal) -> string,
}

@(private)
googleanalytics_literal_access: Google_Analytics_Literal_Access

// Install once from the shared compiler after the checked cursor is available.
googleanalytics_workflow_install_literal :: proc(access: Google_Analytics_Literal_Access) {
	googleanalytics_literal_access = access
}

googleanalytics_workflow_decode :: proc(id: ga.ID, value: Social_Literal) -> (ga.Operands, bool) {
	return googleanalytics_workflow_decode_with(id, value, googleanalytics_literal_access)
}

googleanalytics_workflow_decode_with :: proc(id: ga.ID, value: Social_Literal, access: Google_Analytics_Literal_Access) -> (ga.Operands, bool) {
	row := ga.get(id)
	if !row.supported || access.kind == nil || access.length == nil || access.member == nil ||
	   access.text == nil || access.raw == nil || access.kind(value) != .Object {
		return nil, false
	}
	count := access.length(value)
	if count < 0 || count > len(row.arguments)+1 do return nil, false
	args: ga.Arguments
	selected := false
	for i in 0..<count {
		key, child, valid := access.member(value, i)
		if !valid do return nil, false
		if key == "select" {
			if selected || access.kind(child) != .Text do return nil, false
			selected = true
			args.select = ga.Selection(access.text(child))
			if args.select == "" do return nil, false
			continue
		}
		found := false
		for desc in row.arguments {
			if key != desc.name do continue
			field, ok := googleanalytics_workflow_argument(desc, child, access)
			if !ok || int(args.count) == len(args.args) do return nil, false
			args.args[args.count] = {key, field}
			args.count += 1
			found = true
			break
		}
		if !found do return nil, false
	}
	operands := ga.pack(row.effect, args)
	if ga.validate(id, operands) != .Ok do return nil, false
	return operands, true
}

@(private)
googleanalytics_workflow_argument :: proc(arg: ga.Argument, val: Social_Literal, fac: Google_Analytics_Literal_Access) -> (ga.Value, bool) {
	kind := fac.kind(val)
	switch arg.kind {
	case .Resource, .Text:
		if kind == .Text do return fac.text(val), true
	case .Flag:
		if kind == .Boolean do return fac.raw(val) == "true", true
	case .Json:
		if kind == .Object do return ga.JSON(fac.raw(val)), true
	case .Texts:
		if kind == .Array do return ga.Texts(fac.raw(val)), true
	case .Page:
		if kind != .Object do return nil, false
		page: ga.Page
		count := fac.length(val)
		if count < 0 || count > 2 do return nil, false
		for i in 0..<count {
			key, child, valid := fac.member(val, i)
			if !valid do return nil, false
			switch key {
			case "pageSize":
				if fac.kind(child) != .Number || page.size != 0 do return nil, false
				n, ok := strconv.parse_u64(fac.raw(child))
				if !ok || n == 0 || n > u64(max(u16)) do return nil, false
				page.size = u16(n)
			case "nextPageToken":
				if fac.kind(child) != .Text || page.token != "" do return nil, false
				page.token = fac.text(child)
				if page.token == "" do return nil, false
			case: return nil, false
			}
		}
		return page, true
	}
	return nil, false
}
