#+test
package modelfetch

import "core:strings"
import "core:testing"
import mc "../modelconfig"

@(private = "file")
ok :: proc(t: ^testing.T, route: mc.Route, source: mc.Source, body: string, want: []string, declared := "", loc := #caller_location) {
	listing, why := decode(route, source, transmute([]u8)body, context.temp_allocator)
	testing.expect_value(t, why, Reason.None, loc = loc)
	testing.expect_value(t, listing.source, source, loc = loc)
	testing.expect_value(t, listing.declared, declared, loc = loc)
	testing.expect_value(t, len(listing.models), len(want), loc = loc)
	if len(listing.models) == len(want) {
		for name, i in want {
			testing.expect_value(t, listing.models[i], name, loc = loc)
		}
	}
}

@(private = "file")
refused :: proc(t: ^testing.T, route: mc.Route, source: mc.Source, body: string, want: Reason, loc := #caller_location) {
	listing, why := decode(route, source, transmute([]u8)body, context.temp_allocator)
	testing.expect_value(t, why, want, loc = loc)
	testing.expect_value(t, len(listing.models), 0, loc = loc)
}

@(private = "file")
codex_page :: proc(body: string) -> (names: []string, page: Codex_Page, bad: bool) {
	collected := names_make(context.temp_allocator)
	s := Scanner{data = transmute([]u8)body}
	decode_codex_result(&s, &collected, &page, context.temp_allocator)
	return collected.list[:], page, !at_end(&s) || collected.why != .None
}

@(test)
literal_body_of_each_source :: proc(t: ^testing.T) {
	ok(t, .Anthropic, .Anthropic_Api, `{"data":[{"type":"model","id":"fake-a","display_name":"A"},{"id":"vend/fake@1:free[x]"}],"has_more":false,"first_id":"fake-a","last_id":null}`, {"fake-a", "vend/fake@1:free[x]"})
	ok(t, .OpenAI, .OpenAI_Api, `{"object":"list","data":[{"id":"fake-o","object":"model","created":1,"owned_by":"x"}]}`, {"fake-o"})
	ok(t, .Gemini, .Gemini_Api, `{"models":[{"name":"models/fake-g","supportedGenerationMethods":["x"]}]}`, {"fake-g"})
	ok(t, .OpenRouter, .OpenRouter_Api, `{"data":[{"id":"vend/fake-r","pricing":{"prompt":"0.1","nested":[1,-2.5e+3,true,null]}}],"links":{"next":null}}`, {"vend/fake-r"})
	catalogue := `{"other":{"models":{"nope":{}}},"google":{"id":"google","models":{"fake-d":{"limit":{"context":1}},"fake-e":{}}},"anthropic":{"models":{"fake-f":{}}},"openai":{"models":{"fake-h":{}}}}`
	ok(t, .Gemini, .Models_Dev, catalogue, {"fake-d", "fake-e"})
	ok(t, .Claude_Code, .Models_Dev, catalogue, {"fake-f"})
	ok(t, .OpenAI, .Models_Dev, catalogue, {"fake-h"})
	// Escapes decode to the exact bytes.
	ok(t, .OpenAI, .OpenAI_Api, `{"data":[{"id":"vend\/fake-\u0041"}]}`, {"vend/fake-A"})

	names, page, bad := codex_page(`{"data":[{"id":"x","model":"fake-c","isDefault":false},{"model":"fake-default-1","isDefault":true,"hidden":false}],"nextCursor":"c2"}`)
	testing.expect(t, !bad)
	testing.expect_value(t, len(names), 2)
	testing.expect_value(t, names[1], "fake-default-1")
	testing.expect_value(t, page.declared, "fake-default-1")
	testing.expect_value(t, page.defaults, 1)
	testing.expect_value(t, page.cursor, "c2")
}

@(test)
no_default_from_order_dates_or_alias :: proc(t: ^testing.T) {
	ok(t, .Anthropic, .Anthropic_Api, `{"data":[{"id":"fake-new","created_at":"2026-12-01","default":true},{"id":"fake-old","created_at":"2020-01-01"}],"default":"fake-old"}`, {"fake-new", "fake-old"})
	ok(t, .OpenRouter, .OpenRouter_Api, `{"data":[{"id":"~vend/fake-latest","isDefault":true},{"id":"vend/fake-2"}]}`, {"~vend/fake-latest", "vend/fake-2"})
	_, page, bad := codex_page(`{"data":[{"model":"fake-first"},{"model":"fake-second","isDefault":false}],"nextCursor":null}`)
	testing.expect(t, !bad)
	testing.expect_value(t, page.declared, "")
	testing.expect_value(t, page.defaults, 0)
}

@(test)
partial_forms_are_refused :: proc(t: ^testing.T) {
	refused(t, .Anthropic, .Anthropic_Api, `{"data":[{"id":"fake"}],"has_more":true}`, .Partial)
	refused(t, .OpenRouter, .OpenRouter_Api, `{"data":[{"id":"fake"}],"links":{"next":"https://x.invalid/2"}}`, .Partial)
	refused(t, .Gemini, .Gemini_Api, `{"models":[{"name":"models/fake"}],"nextPageToken":"abc"}`, .Partial)
	refused(t, .OpenAI, .OpenAI_Api, `{"data":[]}`, .Empty)
	ok(t, .Gemini, .Gemini_Api, `{"models":[{"name":"models/fake"}],"nextPageToken":""}`, {"fake"})
}

@(test)
malformed_duplicate_deep_and_truncated :: proc(t: ^testing.T) {
	good := `{"data":[{"id":"fake-a","extra":{"a":[1,"two",false]}}],"has_more":false}`
	ok(t, .OpenAI, .OpenAI_Api, good, {"fake-a"})
	// Every proper prefix is truncated.
	for n in 0 ..< len(good) {
		refused(t, .OpenAI, .OpenAI_Api, good[:n], .Malformed)
	}
	for tail in ([]string{"x", "{}", "]", ","}) {
		refused(t, .OpenAI, .OpenAI_Api, strings.concatenate({good, tail}, context.temp_allocator), .Malformed)
	}
	for body in ([]string{
		`[]`, `{"models":[]}`, `{"data":{}}`, `{"data":[1]}`, `{"data":[{}]}`,
		`{"data":[{"id":1}]}`, `{"data":[{"id":"a","id":"b"}]}`, `{"data":[],"data":[]}`,
		`{"data":[{"id":"a"}],"has_more":1}`, `{"data":[{"id":"a"}],"x":01}`, `{"data":[{"id":"a"}],"x":1.}`,
		`{"data":[{"id":"a"}],"x":"\q"}`, `{"data":[{"id":"a"}],"x":"\ud800"}`, "{\"data\":[{\"id\":\"a\"}],\"x\":\"\x01\"}",
		"{\"data\":[{\"id\":\"a\"}],\"x\":\"\xc0\xaf\"}", `{"data":[{"id":"a"},]}`, `{"data":[{"id":"a"}],}`, `{"data" [{"id":"a"}]}`,
	}) {
		refused(t, .OpenAI, .OpenAI_Api, body, .Malformed)
	}
	// 32 containers are accepted, 33 are not. The document itself is one.
	for depth in ([]int{31, 32}) {
		body := strings.concatenate({`{"data":[{"id":"a"}],"x":`, strings.repeat("[", depth, context.temp_allocator), strings.repeat("]", depth, context.temp_allocator), `}`}, context.temp_allocator)
		if depth == 31 {
			ok(t, .OpenAI, .OpenAI_Api, body, {"a"})
		} else {
			refused(t, .OpenAI, .OpenAI_Api, body, .Malformed)
		}
	}
	_, _, bad := codex_page(`{"data":[{"model":"a","model":"b"}]}`)
	testing.expect(t, bad)
}

@(test)
one_bad_id_refuses_all :: proc(t: ^testing.T) {
	long := strings.repeat("a", 257, context.temp_allocator)
	for id in ([]string{"", "has space", "-flag", `\u00e9`, `a\n`, long, strings.repeat("a", 2000, context.temp_allocator)}) {
		body := strings.concatenate({`{"data":[{"id":"fine"},{"id":"`, id, `"}]}`}, context.temp_allocator)
		refused(t, .OpenAI, .OpenAI_Api, body, .Bad_Model)
	}
	edge := strings.repeat("a", 256, context.temp_allocator)
	ok(t, .OpenAI, .OpenAI_Api, strings.concatenate({`{"data":[{"id":"`, edge, `"}]}`}, context.temp_allocator), {edge})
	ok(t, .OpenAI, .OpenAI_Api, `{"data":[{"id":"twice"},{"id":"twice"}]}`, {"twice"})
}

@(test)
too_many_models :: proc(t: ^testing.T) {
	for count in ([]int{mc.MAX_MODELS, mc.MAX_MODELS + 1}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"data":[`)
		for i in 0 ..< count {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			strings.write_string(&b, `{"id":"fake-`)
			strings.write_int(&b, i)
			strings.write_string(&b, `"}`)
		}
		strings.write_string(&b, "]}")
		listing, why := decode(.OpenAI, .OpenAI_Api, b.buf[:], context.temp_allocator)
		testing.expect_value(t, why, Reason.None if count == mc.MAX_MODELS else Reason.Too_Many)
		testing.expect_value(t, len(listing.models), count if count == mc.MAX_MODELS else 0)
	}
}

@(test)
gemini_prefix_is_required_and_dropped :: proc(t: ^testing.T) {
	ok(t, .Gemini, .Gemini_Api, `{"models":[{"name":"models/fake/models/x"}]}`, {"fake/models/x"})
	refused(t, .Gemini, .Gemini_Api, `{"models":[{"name":"fake"}]}`, .Malformed)
	refused(t, .Gemini, .Gemini_Api, `{"models":[{"name":"tunedModels/fake"}]}`, .Malformed)
	refused(t, .Gemini, .Gemini_Api, `{"models":[{"name":"models/"}]}`, .Bad_Model)
}
