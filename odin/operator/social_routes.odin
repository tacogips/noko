package operator

import registry "../connectors/registry"

SOCIAL_FIRST :: 217

social_count :: proc "contextless" () -> int {
	families, valid := registry.social_families()
	if !valid {return 0}
	total := 0
	for family in families {
		if family != nil {total += len(family.operations)}
	}
	return total
}

// Returns a relative extension row with its absolute discovery ordinal.
social_at :: proc "contextless" (i: int) -> (Entry, bool) {
	if i < 0 {return {}, false}
	families, valid := registry.social_families()
	if !valid {return {}, false}
	offset := i
	for family in families {
		if family == nil {continue}
		if offset < len(family.operations) {
			entry := social_entry(family.social.operations[offset])
			entry.index = SOCIAL_FIRST + i
			return entry, true
		}
		offset -= len(family.operations)
	}
	return {}, false
}

social_lookup :: proc "contextless" (id: string) -> (Entry, bool) {
	families, valid := registry.social_families()
	if !valid {return {}, false}
	index := SOCIAL_FIRST
	for family in families {
		if family == nil {continue}
		for row in family.social.operations {
			if row.id == id {
				entry := social_entry(row)
				entry.index = index
				return entry, true
			}
			index += 1
		}
	}
	return {}, false
}

@(private)
social_entry :: proc "contextless" (row: registry.Social_Operation) -> Entry {
	effects: Effects
	for effect in row.effects {
		switch effect {
		case .Reads_Local: effects += {.Reads_Local}
		case .Reads_Store: effects += {.Reads_Store}
		case .Writes_Store: effects += {.Writes_Store}
		case .Listens: effects += {.Listens}
		case .Reads_Profile: effects += {.Reads_Profile}
		case .Writes_Profile: effects += {.Writes_Profile}
		case .Network: effects += {.Network}
		}
	}
	result: Result
	switch row.result {
	case .Invalid, .Line: result = .Line
	case .Report: result = .Report
	case .Json: result = .Json
	case .Snapshot: result = .Snapshot
	case .Stream: result = .Stream
	case .Text: result = .Text
	}
	return {
		op = .Connector, id = row.id, group = .Connector, label = row.name,
		syntax = row.syntax, example = row.example, example2 = row.example2,
		effect = effects, effect_in = row.effect, grant = .Connector_Operation, grant_text = row.name,
		condition = row.rights, offline = "noko connector FAMILY --help --operations",
		limit = row.limits, result = result,
	}
}

@(private)
render_social_entry :: proc "contextless" (entry: Entry, storage: []u8) -> ([]u8, bool) {
	result: string
	switch entry.result {
	case .Line: result = "line"
	case .Report: result = "report"
	case .Json: result = "json"
	case .Snapshot: result = "snapshot"
	case .Stream: result = "stream"
	case .Text: result = "text"
	}
	writer := Writer{buf = storage}
	render_entry(&writer, entry)
	field(&writer, "grant:   ", entry.grant_text)
	field(&writer, "result:  ", result)
	if writer.total > len(storage) {return nil, false}
	return storage[:writer.total], true
}

render_social :: proc "contextless" (id: string, storage: []u8) -> ([]u8, bool) {
	entry, ok := social_lookup(id)
	if !ok {return nil, false}
	return render_social_entry(entry, storage)
}

// For streaming a list after resolving the family once through the registry.
// The row must come from that validated immutable registration.
render_social_operation :: proc "contextless" (row: registry.Social_Operation, storage: []u8) -> ([]u8, bool) {
	return render_social_entry(social_entry(row), storage)
}
