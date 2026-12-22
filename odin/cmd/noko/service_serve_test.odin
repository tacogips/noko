package main

import operator "../../operator"
import sm "../../servicemanifest"
import "core:strings"
import "core:testing"

// Every top-level word the shipped CLI table registers is reserved, so a plugin can
// never shadow a shipped command. The table is the authoritative source.
@(test)
service_reserved_covers_every_shipped_top_level_command :: proc(t: ^testing.T) {
	seen := 0
	for i in 0 ..< operator.count() {
		e, ok := operator.at(i)
		testing.expect(t, ok)
		for alt in strings.split_iterator(&e.syntax, "|") {
			rest := strings.trim_space(alt)
			if !strings.has_prefix(rest, "noko ") {continue}
			rest = rest[len("noko "):]
			end := strings.index_byte(rest, ' ')
			word := rest if end < 0 else rest[:end]
			if len(word) == 0 || word[0] == '-' {continue}
			found := false
			for r in SERVICE_RESERVED {
				if r == word {found = true}
			}
			testing.expectf(t, found, "top-level command %q is missing from SERVICE_RESERVED", word)
			seen += 1
		}
	}
	testing.expect(t, seen > 0)
	for word in ([?]string{"topic", "events"}) {
		found := false
		for r in SERVICE_RESERVED {
			if r == word {found = true}
		}
		testing.expectf(t, found, "%q must be reserved", word)
	}
}

@(test)
service_serve_parse_accepts_each_order_and_profile :: proc(t: ^testing.T) {
	opts, ok := service_serve_parse([]string{"--once", "--root", "/private/root", "--profile", "reader"})
	testing.expect(t, ok)
	testing.expect_value(t, opts.root, "/private/root")
	testing.expect_value(t, opts.profile, "reader")
	testing.expect_value(t, opts.ceiling, sm.Scopes{.Discover, .Read})
	opts, ok = service_serve_parse([]string{"--profile", "inspect", "--root", "/r", "--once"})
	testing.expect(t, ok)
	testing.expect_value(t, opts.ceiling, sm.Scopes{.Discover})
}

@(test)
service_serve_parse_refuses_malformed_argv :: proc(t: ^testing.T) {
	long_root := [1026]u8{}
	for i in 0 ..< len(long_root) {long_root[i] = 'a'}
	long_root[0] = '/'
	invalid := [?][]string {
		{},
		{"--once"},
		{"--root", "/r", "--profile", "reader"},
		{"--once", "--root", "/r"},
		{"--once", "--profile", "reader"},
		{"--once", "--once", "--root", "/r", "--profile", "reader"},
		{"--once", "--root", "/r", "--root", "/r", "--profile", "reader"},
		{"--once", "--root", "/r", "--profile", "reader", "--profile", "reader"},
		{"--once", "--root", "/r", "--profile", "admin"},
		{"--once", "--root", "/r", "--profile", ""},
		{"--once", "--root", "/r", "--profile"},
		{"--once", "--root", "--profile", "reader"},
		{"--once", "--root", "", "--profile", "reader"},
		{"--once", "--root", "relative", "--profile", "reader"},
		{"--once", "--root", "/", "--profile", "reader"},
		{"--once", "--root", "/r", "--profile", "reader", "--scope", "read"},
		{"--once", "--root", "/r", "--profile", "reader", "extra"},
		{"--once", "--root", "/r", "--profile", "reader", "--id", "x"},
		{"--once", "--root", "/r", "--profile", "reader", "--executable-only"},
		{"--once", "--root", "/r\x00x", "--profile", "reader"},
		{"--once", "--root", string(long_root[:]), "--profile", "reader"},
	}
	for form in invalid {
		_, ok := service_serve_parse(form)
		testing.expectf(t, !ok, "accepted %v", form)
	}
}

@(test)
service_discover_root_spelling_is_absolute_and_clean :: proc(t: ^testing.T) {
	good := [?]string{"/r", "/private/root", "/a/b.c/d"}
	for g in good {
		testing.expectf(t, service_root_clean_ok(g), "%q should be clean", g)
	}
	bad := [?]string{"", "/", "x", "relative/x", "/r/", "//r", "/r//s", "/r/./s", "/r/..", "/../r", "/r\x00s"}
	for b in bad {
		testing.expectf(t, !service_root_clean_ok(b), "%q should be refused", b)
	}
}

@(test)
service_discover_root_argv_is_usage_before_any_io :: proc(t: ^testing.T) {
	forms := [?][]string {
		{"discover", "--root", "x", "--profile", "reader"},
		{"discover", "--root", "/r/", "--profile", "reader"},
		{"discover", "--root", "/r", "--root", "/r", "--profile", "reader"},
		{"discover", "--root", "--profile", "reader"},
		{"discover", "--root", "/r"},
	}
	for form in forms {
		testing.expectf(t, service_main(form) == 2, "%v should be a usage error", form)
	}
}

@(test)
service_serve_reserved_names_have_no_repeats :: proc(t: ^testing.T) {
	for a, i in SERVICE_RESERVED {
		for b in SERVICE_RESERVED[i + 1:] {
			testing.expect(t, a != b)
		}
	}
}
