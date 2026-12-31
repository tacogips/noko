#+test
package main

import "core:strings"
import "core:testing"
import guides "../../guides"
import mc "../../modelconfig"
import operator "../../operator"

@(test)
guides_match_the_dispatch :: proc(t: ^testing.T) {
	dispatch := make(map[string]bool, allocator = context.temp_allocator)
	add_dispatch_words(&dispatch)
	testing.expect(t, len(dispatch) > 1)
	for word in dispatch {
		if word == "help" {continue}
		_, known := guides.find(word)
		testing.expectf(t, known, "dispatched command %q has no guide", word)
	}
	for i in 0 ..< guides.count() {
		g, _ := guides.at(i)
		testing.expectf(t, g.word in dispatch, "guide %q has no dispatched command", g.word)
	}
}

// `word` occurs in text with no [a-z0-9-] byte on either side.
@(private = "file")
holds_word :: proc(text, word: string) -> bool {
	joins :: proc(c: u8) -> bool {return c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-'}
	for from := 0; from < len(text); {
		at := strings.index(text[from:], word)
		if at < 0 {return false}
		at += from
		end := at + len(word)
		if (at == 0 || !joins(text[at - 1])) && (end == len(text) || !joins(text[end])) {return true}
		from = at + 1
	}
	return false
}

@(private = "file")
command_token :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c == '-') {return false}
	}
	return len(s) > 0
}

@(test)
guides_name_every_registered_operation :: proc(t: ^testing.T) {
	compared := 0
	for i in 0 ..< operator.count() {
		e, ok := operator.at(i)
		testing.expect(t, ok)
		syntax := e.syntax
		for alternative in strings.split_iterator(&syntax, "|") {
			rest := strings.trim_space(alternative)
			if !strings.has_prefix(rest, "noko ") {continue}
			rest = rest[len("noko "):]
			word, _ := strings.split_iterator(&rest, " ")
			action, _ := strings.split_iterator(&rest, " ")
			if !command_token(word) || !command_token(action) || word[0] == '-' {continue}
			g, known := guides.find(word)
			testing.expectf(t, known, "registered command %q has no guide", word)
			testing.expectf(t, holds_word(g.body, action), "guide %s lacks %s", word, action)
			compared += 1
		}
	}
	testing.expectf(t, compared >= 80, "only %d operations were compared", compared)
}

@(test)
guide_branch_precedes_the_model_defaults :: proc(t: ^testing.T) {
	call :: "guide_main(args[1:])"
	testing.expect_value(t, strings.count(MAIN_SOURCE, call), 1)
	branch := strings.index(MAIN_SOURCE, call)
	root := strings.index(MAIN_SOURCE, "root_help())")
	defaults := strings.index(MAIN_SOURCE, "model_args_apply(args)")
	testing.expect(t, root >= 0 && root < branch)
	testing.expect(t, defaults > branch)
}

@(test)
model_help_selects_its_text :: proc(t: ^testing.T) {
	none := [][]string{{}, {"list"}, {"lists", "--help"}, {"", "--help"}, {"show", "--", "--help"}}
	for args in none {
		text, ok := model_help(args)
		testing.expectf(t, !ok && text == "", "%v was helped", args)
	}
	Case :: struct {
		args: []string,
		want: string,
	}
	cases := []Case {
		{{"--help"}, MODEL_HELP},
		{{"-h"}, MODEL_HELP},
		{{"--output", "json", "-h"}, MODEL_HELP},
		{{"list", "--help"}, MODEL_LIST_HELP},
		{{"show", "x", "-h"}, MODEL_SHOW_HELP},
		{{"refresh", "--route", "codex", "--help"}, MODEL_REFRESH_HELP},
		{{"refresh", "pricing", "--help"}, MODEL_PRICING_HELP},
		{{"default", "set", "--help"}, MODEL_DEFAULT_HELP},
	}
	for c in cases {
		text, ok := model_help(c.args)
		testing.expectf(t, ok, "%v was not helped", c.args)
		testing.expect_value(t, text, c.want)
	}
	for text in ([]string{MODEL_HELP, MODEL_LIST_HELP, MODEL_SHOW_HELP, MODEL_REFRESH_HELP, MODEL_PRICING_HELP, MODEL_DEFAULT_HELP}) {
		testing.expect(t, strings.has_prefix(text, "usage: noko model "))
		testing.expect_value(t, strings.count(text, "usage: "), 1)
	}
}

@(test)
model_help_names_every_route_and_source :: proc(t: ^testing.T) {
	for r in mc.Route {
		name := mc.route_name(r)
		for text in ([]string{MODEL_HELP, MODEL_REFRESH_HELP, MODEL_DEFAULT_HELP}) {
			testing.expectf(t, holds_word(text, name), "help lacks route %s", name)
		}
	}
	for source in mc.Source {
		if source == .None || source == .Test_Loopback {continue}
		name := mc.source_name(source)
		testing.expectf(t, holds_word(MODEL_HELP, name), "help lacks source %s", name)
		// The one table row of this source, without its first column.
		rows := 0
		text: string = MODEL_REFRESH_HELP
		for line in strings.split_lines_iterator(&text) {
			if !strings.has_prefix(line, name) || len(line) == len(name) || line[len(name)] != ' ' {continue}
			rows += 1
			columns := line[len(name):]
			for r in mc.Route {
				testing.expectf(t, holds_word(columns, mc.route_name(r)) == mc.source_allowed(r, source),
					"row %s disagrees about route %s", name, mc.route_name(r))
			}
		}
		testing.expectf(t, rows == 1, "source %s has %d rows", name, rows)
	}
}
