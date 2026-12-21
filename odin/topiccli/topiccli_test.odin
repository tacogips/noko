package topiccli

import tp "../topics"
import wb "../workboard"
import "core:strings"
import "core:testing"

// Complete valid argv for one action, built into caller storage.
@(private)
good_args :: proc(a: Action, buf: ^[24]string) -> []string {
	n := 0
	put :: proc(dst: ^[24]string, count: ^int, vals: ..string) {
		for v in vals {
			dst[count^] = v
			count^ += 1
		}
	}
	name := ACTION_NAMES[a]
	op := strings.concatenate({OPERATION_PREFIX, name}, context.temp_allocator)
	put(buf, &n, name, "--store", "dir", "--bot", "42")
	#partial switch a {
	case .List:
		return buf[:n]
	case .Show:
		put(buf, &n, "--topic", "topic:alpha")
		return buf[:n]
	case .Activity:
		put(buf, &n, "--topic", "topic:alpha", "--cursor", "42/topic:alpha/0", "--limit", "32")
		return buf[:n]
	}
	put(buf, &n, "--topic", "topic:alpha", "--profile", "local", "--target", "local", "--operation", op, "--write")
	#partial switch a {
	case .Create:
		put(buf, &n, "--title", "Inbox", "--order", "0", "--expected", "0")
	case .Rename:
		put(buf, &n, "--title", "Renamed", "--expected", "1")
	case .Reorder:
		put(buf, &n, "--order", "1", "--index", "0", "--expected", "1")
	case .Pin, .Unpin:
		put(buf, &n, "--order", "1", "--expected", "1")
	case .Snooze:
		put(buf, &n, "--until", "100", "--expected", "1")
	case:
		put(buf, &n, "--expected", "1")
	}
	return buf[:n]
}

@(test)
canonical_integers_only :: proc(t: ^testing.T) {
	v, ok := parse_u63("0")
	testing.expect(t, ok && v == 0)
	v, ok = parse_u63("9223372036854775807")
	testing.expect(t, ok && v == 9223372036854775807)
	for bad in ([]string{"", "00", "01", "+1", "-1", " 1", "1 ", "1x", "9223372036854775808", "9999999999999999999", "99999999999999999999", "٣"}) {
		_, good := parse_u63(bad)
		testing.expectf(t, !good, "%q must be refused", bad)
	}
}

@(test)
help_forms_are_standalone :: proc(t: ^testing.T) {
	_, u := parse({"--help"})
	testing.expect_value(t, u, Usage.Help_Root)
	_, u = parse({"-h"})
	testing.expect_value(t, u, Usage.Help_Root)
	r, u2 := parse({"pause", "--help"})
	testing.expect_value(t, u2, Usage.Help_Action)
	testing.expect_value(t, r.action, Action.Pause)
	for bad in ([][]string{{}, {"pause", "--help", "x"}, {"--help", "pause"}, {"bogus"}, {"List"}, {"pause", "-h", "--store", "x"}}) {
		_, u = parse(bad)
		testing.expectf(t, u == .Bad, "%v must be refused", bad)
	}
}

@(test)
every_action_parses_its_complete_form :: proc(t: ^testing.T) {
	for a in Action {
		buf: [24]string
		args := good_args(a, &buf)
		req, u := parse(args)
		testing.expectf(t, u == .None, "%v must parse", a)
		testing.expect_value(t, req.action, a)
		testing.expect_value(t, req.bot, tp.MainBot_ID(42))
		testing.expect_value(t, req.store, "dir")
	}
}

@(test)
reads_refuse_consent_and_writes_need_all_of_it :: proc(t: ^testing.T) {
	for a in Action {
		buf: [24]string
		args := good_args(a, &buf)
		// Drop each option in turn. Required ones must be refused, optional ones accepted.
		_, required := allowed(a)
		for skip := 1; skip < len(args); {
			// Option names sit at odd positions for pairs. Find the name boundaries.
			name := args[skip]
			width := 1 if name == "--write" else 2
			trimmed := make([dynamic]string, context.temp_allocator)
			append(&trimmed, ..args[:skip])
			append(&trimmed, ..args[skip + width:])
			_, u := parse(trimmed[:])
			needed := false
			for f in Flag {
				if f in required && FLAG_NAMES[f] == name {needed = true}
			}
			testing.expectf(t, (u == .Bad) == needed, "%v without %s", a, name)
			skip += width
		}
		// Consent flags never ride on a read.
		if !is_write(a) {
			extra := make([dynamic]string, context.temp_allocator)
			append(&extra, ..args)
			append(&extra, "--write")
			_, u := parse(extra[:])
			testing.expectf(t, u == .Bad, "%v read with --write", a)
		}
	}
}

@(test)
consent_must_match_exactly :: proc(t: ^testing.T) {
	for a in Action {
		if !is_write(a) {continue}
		buf: [24]string
		args := good_args(a, &buf)
		for i in 0 ..< len(args) - 1 {
			variants: []string
			switch args[i] {
			case "--profile": variants = []string{"remote", "Local", "", "local "}
			case "--target": variants = []string{"remote", "LOCAL", "", "local/"}
			case "--operation":
				// Another action's operation, a prefix, a suffix and a case change.
				other := ACTION_NAMES[Action((int(a) + 1) % len(Action))]
				upper := strings.to_upper(args[i + 1], context.temp_allocator)
				longer := strings.concatenate({args[i + 1], "x"}, context.temp_allocator)
				foreign_op := strings.concatenate({OPERATION_PREFIX, other}, context.temp_allocator)
				variants = []string{foreign_op,"noko.topic.", "noko.topic", args[i + 1][:len(args[i + 1]) - 1], upper, longer}
			case: continue
			}
			for v in variants {
				changed := make([]string, len(args), context.temp_allocator)
				copy(changed, args)
				changed[i + 1] = v
				_, u := parse(changed)
				testing.expectf(t, u == .Bad, "%v with %s %q", a, args[i], v)
			}
		}
	}
	// Create observes revision zero only.
	buf: [24]string
	args := good_args(.Create, &buf)
	for i in 0 ..< len(args) - 1 {
		if args[i] == "--expected" {
			args[i + 1] = "1"
		}
	}
	_, u := parse(args)
	testing.expect_value(t, u, Usage.Bad)
}

@(test)
repeated_unknown_and_extraneous_options_are_refused :: proc(t: ^testing.T) {
	buf: [24]string
	args := good_args(.Pause, &buf)
	for extra in ([][]string{{"--bot", "42"}, {"--write"}, {"--title", "x"}, {"--order", "1"}, {"--until", "5"}, {"--repo", "x"}, {"--project", "x"}, {"--local-only", "x"}, {"--allow-node", "x"}, {"--remote-ref", "x"}, {"--sync", "x"}, {"--set-policy", "x"}, {"--cursor", "1/topic:alpha/0"}, {"--output", "json"}}) {
		more := make([dynamic]string, context.temp_allocator)
		append(&more, ..args)
		append(&more, ..extra)
		_, u := parse(more[:])
		testing.expectf(t, u == .Bad, "%v must be refused", extra)
	}
	// A valueless trailing option and stray words.
	_, u := parse({"list", "--store", "d", "--bot"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"list", "stray", "--store", "d", "--bot", "1"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"list", "--store", "d", "--bot", "0"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"list", "--store", "", "--bot", "1"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"list", "--store", "d", "--bot", "1", "--output", "yaml"})
	testing.expect_value(t, u, Usage.Bad)
	_, u = parse({"list", "--store", "d", "--bot", "1", "--topic", "topic:a"})
	testing.expect_value(t, u, Usage.Bad)
}

@(test)
topic_grammar_is_the_typed_workboard_grammar :: proc(t: ^testing.T) {
	for bad in ([]string{"Invalid", "-bad", "invalid_name", "topic:", "topic:UP", "topic:a_b", "topic:a b", "general", "topic:\x00"}) {
		_, u := parse({"show", "--store", "d", "--bot", "1", "--topic", bad})
		testing.expectf(t, u == .Bad, "%q must be refused", bad)
	}
	req, u := parse({"show", "--store", "d", "--bot", "1", "--topic", "topic:general-2"})
	testing.expect_value(t, u, Usage.None)
	id, _ := wb.topic_make("topic:general-2")
	testing.expect_value(t, req.topic, id)
}

@(test)
cursor_must_name_the_same_bot_and_topic :: proc(t: ^testing.T) {
	good :: proc(cursor: string) -> Usage {
		_, u := parse({"activity", "--store", "d", "--bot", "42", "--topic", "topic:alpha", "--cursor", cursor, "--limit", "5"})
		return u
	}
	testing.expect_value(t, good("42/topic:alpha/0"), Usage.None)
	testing.expect_value(t, good("42/topic:alpha/31"), Usage.None)
	for bad in ([]string{"43/topic:alpha/0", "42/topic:beta/0", "0/topic:alpha/0", "42/topic:alpha", "42//0", "42/topic:alpha/0/1", "42/topic:alpha/-1", "42/topic:alpha/", "/topic:alpha/0", "42/Alpha/0", "42/topic:alpha/01", "abc"}) {
		testing.expectf(t, good(bad) == .Bad, "%q must be refused", bad)
	}
	for limit in ([]string{"0", "33", "-1", "x", "", "032"}) {
		_, u := parse({"activity", "--store", "d", "--bot", "42", "--topic", "topic:alpha", "--cursor", "42/topic:alpha/0", "--limit", limit})
		testing.expectf(t, u == .Bad, "limit %q must be refused", limit)
	}
	req, u := parse({"activity", "--store", "d", "--bot", "42", "--topic", "topic:alpha", "--cursor", "42/topic:alpha/7", "--limit", "32"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, req.cursor.after, tp.Sequence(7))
	testing.expect_value(t, req.limit, 32)
}

@(test)
titles_are_exact_valid_utf8_within_256_bytes :: proc(t: ^testing.T) {
	with_title :: proc(title: string) -> (Request, Usage) {
		return parse({"rename", "--store", "d", "--bot", "1", "--topic", "topic:a", "--title", title, "--profile", "local", "--target", "local", "--operation", "noko.topic.rename", "--write", "--expected", "1"})
	}
	req, u := with_title("日本語 \"quoted\" \\ tab\there")
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, req.title, "日本語 \"quoted\" \\ tab\there")
	long := strings.repeat("x", 256, context.temp_allocator)
	_, u = with_title(long)
	testing.expect_value(t, u, Usage.None)
	_, u = with_title(strings.concatenate({long, "x"}, context.temp_allocator))
	testing.expect_value(t, u, Usage.Bad)
	for bad in ([]string{"", "   ", "a\x00b", "\xff\xfe"}) {
		_, u = with_title(bad)
		testing.expectf(t, u == .Bad, "%q must be refused", bad)
	}
}

@(test)
index_and_order_are_typed_and_bounded :: proc(t: ^testing.T) {
	reorder :: proc(order, index: string) -> Usage {
		_, u := parse({"reorder", "--store", "d", "--bot", "1", "--topic", "topic:a", "--order", order, "--index", index, "--profile", "local", "--target", "local", "--operation", "noko.topic.reorder", "--write", "--expected", "1"})
		return u
	}
	testing.expect_value(t, reorder("0", "0"), Usage.None)
	testing.expect_value(t, reorder("9223372036854775807", "31"), Usage.None)
	testing.expect_value(t, reorder("0", "32"), Usage.Bad)
	testing.expect_value(t, reorder("-1", "0"), Usage.Bad)
	testing.expect_value(t, reorder("0", "256"), Usage.Bad)
	testing.expect_value(t, reorder("9223372036854775808", "0"), Usage.Bad)
}

@(test)
rendering_escapes_and_is_bounded :: proc(t: ^testing.T) {
	buf: [256]u8
	o := Out{data = buf[:]}
	out_escaped(&o, "a\"b\\c\n\r\t\x01\x7f日")
	testing.expect_value(t, string(out_bytes(&o)), "a\\\"b\\\\c\\n\\r\\t\\u0001\\u007f日")
	small: [4]u8
	s := Out{data = small[:]}
	out_str(&s, "abcdefgh")
	testing.expect(t, s.over)
	out_str(&s, "")
	testing.expect(t, s.over)
	id, _ := wb.topic_make("topic:alpha")
	v := tp.View{id = id, life = .Snoozed, revision = 7, deadline = 99, index = 2, pinned = true}
	v.title_n = u16(copy(v.title[:], "T\"x"))
	big: [512]u8
	j := Out{data = big[:]}
	render_view_json(&j, 42, &v)
	testing.expect_value(t, string(out_bytes(&j)), `{"bot":42,"id":"topic:alpha","title":"T\"x","lifecycle":"snoozed","pinned":true,"index":2,"revision":7,"deadline":99}`)
}
