package modelfetch

// One decoder per documented answer. A default comes only from a field the
// source documents as its default; order, dates and aliases say nothing.

import "core:mem"
import mc "../modelconfig"
import pm "../profilemodels"

// Names collected so far, in source order without duplicates.
@(private)
Names :: struct {
	list: [dynamic]string,
	seen: map[string]bool,
	why:  Reason,
}

@(private)
names_make :: proc(a: mem.Allocator) -> Names {
	n: Names
	n.list.allocator = a
	n.seen = make(map[string]bool, a)
	return n
}

// One ID that fails syntax or length refuses the whole answer.
@(private)
add_name :: proc(n: ^Names, value: string, long: bool) {
	if n.why != .None {
		return
	}
	if long || !pm.valid(value, .Open) {
		n.why = .Bad_Model
		return
	}
	if value in n.seen {
		return
	}
	if len(n.list) >= mc.MAX_MODELS {
		n.why = .Too_Many
		return
	}
	if _, err := append(&n.list, value); err != nil {
		n.why = .Memory
		return
	}
	n.seen[value] = true
}

@(private)
bool_value :: proc(s: ^Scanner) -> bool {
	#partial switch peek_kind(s) {
	case .True:
		literal(s, "true")
		return true
	case .False:
		literal(s, "false")
		return false
	}
	fail(s)
	return false
}

// A wanted key may appear once.
@(private)
once :: proc(s: ^Scanner, seen: ^bool) {
	if seen^ {
		fail(s)
	}
	seen^ = true
}

// data[].FIELD of the OpenAI shaped lists. `partial` collects paging flags.
@(private)
decode_id_list :: proc(s: ^Scanner, names: ^Names, field: string, name_prefix: string, a: mem.Allocator) {
	if peek_kind(s) != .Array || !enter(s, '[') {
		fail(s)
		return
	}
	first := true
	for next_element(s, &first) {
		if peek_kind(s) != .Object || !enter(s, '{') {
			fail(s)
			return
		}
		inner := true
		found := false
		key: [64]u8
		for {
			k, more := next_member(s, &inner, key[:])
			if !more {
				break
			}
			if k == field {
				once(s, &found)
				value, long := string_value(s, a)
				if len(name_prefix) != 0 && !s.bad {
					// The documented resource prefix is dropped.
					if long || len(value) < len(name_prefix) || value[:len(name_prefix)] != name_prefix {
						fail(s)
						return
					}
					value = value[len(name_prefix):]
				}
				if !s.bad {
					add_name(names, value, long)
				}
			} else {
				skip_value(s)
			}
			if s.bad {
				return
			}
		}
		if s.bad || !found {
			fail(s)
			return
		}
	}
}

@(private)
finish :: proc(s: ^Scanner, names: ^Names, partial: bool, declared: string) -> (mc.Listing, Reason) {
	if !at_end(s) {
		return {}, .Malformed
	}
	if partial {
		return {}, .Partial
	}
	if names.why != .None {
		return {}, names.why
	}
	if len(names.list) == 0 {
		return {}, .Empty
	}
	return mc.Listing{declared = declared, models = names.list[:]}, .None
}

// Anthropic, OpenAI and OpenRouter: data[].id with has_more and, for
// OpenRouter, links.next.
@(private)
decode_data :: proc(body: []u8, a: mem.Allocator) -> (mc.Listing, Reason) {
	s := Scanner{data = body}
	names := names_make(a)
	partial := false
	if peek_kind(&s) != .Object || !enter(&s, '{') {
		return {}, .Malformed
	}
	first := true
	got_data, got_more, got_links := false, false, false
	key: [64]u8
	for {
		k, more := next_member(&s, &first, key[:])
		if !more {
			break
		}
		switch k {
		case "data":
			once(&s, &got_data)
			decode_id_list(&s, &names, "id", "", a)
		case "has_more":
			once(&s, &got_more)
			partial = bool_value(&s) || partial
		case "links":
			once(&s, &got_links)
			if peek_kind(&s) == .Object && enter(&s, '{') {
				inner := true
				got_next := false
				lk: [64]u8
				for {
					l, again := next_member(&s, &inner, lk[:])
					if !again {
						break
					}
					if l == "next" {
						once(&s, &got_next)
						if peek_kind(&s) != .Null {
							partial = true
						}
					}
					skip_value(&s)
					if s.bad {
						break
					}
				}
			} else {
				skip_value(&s)
			}
		case:
			skip_value(&s)
		}
		if s.bad {
			return {}, .Malformed
		}
	}
	if !got_data {
		return {}, .Malformed
	}
	return finish(&s, &names, partial, "")
}

@(private)
decode_gemini :: proc(body: []u8, a: mem.Allocator) -> (mc.Listing, Reason) {
	s := Scanner{data = body}
	names := names_make(a)
	partial := false
	if peek_kind(&s) != .Object || !enter(&s, '{') {
		return {}, .Malformed
	}
	first := true
	got_models, got_token := false, false
	key: [64]u8
	for {
		k, more := next_member(&s, &first, key[:])
		if !more {
			break
		}
		switch k {
		case "models":
			once(&s, &got_models)
			decode_id_list(&s, &names, "name", "models/", a)
		case "nextPageToken":
			once(&s, &got_token)
			token, long := string_value(&s, a)
			partial = long || len(token) > 0
		case:
			skip_value(&s)
		}
		if s.bad {
			return {}, .Malformed
		}
	}
	if !got_models {
		return {}, .Malformed
	}
	return finish(&s, &names, partial, "")
}

// models.dev: {providerID: {models: {modelID: {...}}}}.
@(private)
decode_catalogue :: proc(route: mc.Route, body: []u8, a: mem.Allocator) -> (mc.Listing, Reason) {
	provider := catalogue_provider(route)
	if provider == "" {
		return {}, .No_Source
	}
	s := Scanner{data = body}
	names := names_make(a)
	if peek_kind(&s) != .Object || !enter(&s, '{') {
		return {}, .Malformed
	}
	first := true
	got_provider, got_models := false, false
	key: [256]u8
	for {
		k, more := next_member(&s, &first, key[:])
		if !more {
			break
		}
		if k != provider {
			skip_value(&s)
		} else {
			once(&s, &got_provider)
			if peek_kind(&s) != .Object || !enter(&s, '{') {
				return {}, .Malformed
			}
			inner := true
			pk: [256]u8
			for {
				p, again := next_member(&s, &inner, pk[:])
				if !again {
					break
				}
				if p != "models" {
					skip_value(&s)
				} else {
					once(&s, &got_models)
					if peek_kind(&s) != .Object || !enter(&s, '{') {
						return {}, .Malformed
					}
					each := true
					mk: [1024]u8
					for {
						id, one := next_member(&s, &each, mk[:])
						if !one {
							break
						}
						copied, err := make([]u8, len(id), a)
						if err != nil {
							return {}, .Memory
						}
						copy(copied, id)
						// An empty result also covers a key that did not fit.
						add_name(&names, string(copied), len(id) == 0)
						skip_value(&s)
						if s.bad {
							break
						}
					}
				}
				if s.bad {
					return {}, .Malformed
				}
			}
		}
		if s.bad {
			return {}, .Malformed
		}
	}
	if !got_provider || !got_models {
		return {}, .Malformed
	}
	return finish(&s, &names, false, "")
}

// One page of codex app-server `model/list`, the JSON-RPC `result` value.
@(private)
Codex_Page :: struct {
	cursor:   string, // "" on the last page
	defaults: int,
	declared: string,
}

@(private)
decode_codex_result :: proc(s: ^Scanner, names: ^Names, page: ^Codex_Page, a: mem.Allocator) {
	if peek_kind(s) != .Object || !enter(s, '{') {
		fail(s)
		return
	}
	first := true
	got_data, got_cursor := false, false
	key: [64]u8
	for {
		k, more := next_member(s, &first, key[:])
		if !more {
			break
		}
		switch k {
		case "data":
			once(s, &got_data)
			if peek_kind(s) != .Array || !enter(s, '[') {
				fail(s)
				return
			}
			each := true
			for next_element(s, &each) {
				if peek_kind(s) != .Object || !enter(s, '{') {
					fail(s)
					return
				}
				inner := true
				got_model, got_default, is_default := false, false, false
				model: string
				long: bool
				mk: [64]u8
				for {
					m, again := next_member(s, &inner, mk[:])
					if !again {
						break
					}
					switch m {
					case "model":
						once(s, &got_model)
						model, long = string_value(s, a)
					case "isDefault":
						once(s, &got_default)
						is_default = bool_value(s)
					case:
						skip_value(s)
					}
					if s.bad {
						return
					}
				}
				if s.bad || !got_model {
					fail(s)
					return
				}
				add_name(names, model, long)
				if is_default {
					page.defaults += 1
					page.declared = model
				}
			}
		case "nextCursor":
			once(s, &got_cursor)
			if peek_kind(s) == .Null {
				literal(s, "null")
			} else {
				cursor, long := string_value(s, a)
				if long {
					fail(s)
				}
				page.cursor = cursor
			}
		case:
			skip_value(s)
		}
		if s.bad {
			return
		}
	}
	if !got_data {
		fail(s)
	}
}

// The documents of the HTTP sources. Codex answers come over stdio.
decode :: proc(route: mc.Route, source: mc.Source, body: []u8, a: mem.Allocator) -> (mc.Listing, Reason) {
	listing: mc.Listing
	why: Reason
	#partial switch source {
	case .Anthropic_Api, .OpenAI_Api, .OpenRouter_Api:
		listing, why = decode_data(body, a)
	case .Gemini_Api:
		listing, why = decode_gemini(body, a)
	case .Models_Dev:
		listing, why = decode_catalogue(route, body, a)
	case:
		return {}, .No_Source
	}
	if why != .None {
		return {}, why
	}
	listing.source = source
	return listing, .None
}
