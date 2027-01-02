package x_spec

Audience :: enum u8 {Invalid, X, Twitter}
Signer :: enum u8 {Invalid, Bearer, OAuth1, Application}

// Comparable; an omitted value and an explicitly supplied default have
// distinct presence bits. Local rows have no network choices.
Choices :: struct {
	origin: Audience,
	credential: Signer,
	has_origin, has_credential: bool,
}

decode_choices :: proc "contextless" (id: ID, origin, credential: Maybe(string)) -> (Choices, bool) {
	row := get(id)
	switch row.effect {
	case .Unavailable: return {}, false
	case .Local_Read, .Local_Write:
		if id != .collect {return {}, origin == nil && credential == nil}
	case .Read, .Write, .Upload, .Stream:
	}
	result := Choices{origin = .X, credential = .Bearer}
	if text, supplied := origin.?; supplied {
		result.has_origin = true
		switch text {
		case ORIGIN:
		case LEGACY_ORIGIN: result.origin = .Twitter
		case: return {}, false
		}
	}
	if text, supplied := credential.?; supplied {
		result.has_credential = true
		switch text {
		case "bearer":
		case "oauth1": result.credential = .OAuth1
		case "application":
			if id != .update_stream_rules {return {}, false}
			result.credential = .Application
		case: return {}, false
		}
	}
	return result, true
}

// Revalidate comparable choices constructed by a typed caller. A caller
// restores legacy defaults before comparing omission to explicit values.
choices_valid :: proc "contextless" (id: ID, selected: Choices) -> bool {
	row := get(id)
	switch row.effect {
	case .Unavailable: return false
	case .Local_Read, .Local_Write:
		if id != .collect {return selected == {}}
	case .Read, .Write, .Upload, .Stream:
	}
	if selected.origin != .X && (selected.origin != .Twitter || !selected.has_origin) {return false}
	switch selected.credential {
	case .Bearer: return true
	case .OAuth1: return selected.has_credential
	case .Application: return selected.has_credential && id == .update_stream_rules
	case .Invalid: return false
	}
	return false
}
