#+test
package main

import operator "../../operator"
import sm "../../servicemanifest"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

// The reserved plugin names must join every public route. Words come from the
// production dispatch source and the operator registry, never from a copied list.

// Reserved although no route or registry entry starts with it: `ai quota`.
LEGACY_WORD :: "quota"

MAIN_SOURCE :: #load("main.odin", string)
DESKTOP_CHILD_WORD :: "__desktop-job"

// Every `args[1] == "word"` comparison outside comments, without options.
// Count the one inherited-descriptor child separately from the public words.
add_dispatch_words :: proc(words: ^map[string]bool, source_text := MAIN_SOURCE) -> int {
	OPEN :: `args[1] == "`
	source := source_text
	desktop_children := 0
	for line in strings.split_lines_iterator(&source) {
		rest := line
		if comment := strings.index(rest, "//"); comment >= 0 {rest = rest[:comment]}
		for {
			start := strings.index(rest, OPEN)
			if start < 0 {break}
			rest = rest[start + len(OPEN):]
			end := strings.index_byte(rest, '"')
			if end < 0 {break}
			if end > 0 && rest[0] != '-' {
				word := rest[:end]
				if word == DESKTOP_CHILD_WORD {
					desktop_children += 1
				} else {
					words[word] = true
				}
			}
			rest = rest[end + 1:]
		}
	}
	return desktop_children
}

@(test)
desktop_child_dispatch_requires_the_exact_word :: proc(t: ^testing.T) {
	dispatch := make(map[string]bool, allocator = context.temp_allocator)
	absent := add_dispatch_words(&dispatch, `if args[1] == "run" {} // args[1] == "__desktop-job"`)
	testing.expect_value(t, absent, 0)
	testing.expect(t, "run" in dispatch)

	wrong := add_dispatch_words(&dispatch, `if args[1] == "__desktop-job-extra" {}`)
	testing.expect_value(t, wrong, 0)
	testing.expect(t, "__desktop-job-extra" in dispatch)
}

// The second word of every `noko ...` syntax alternative, without options.
add_registry_words :: proc(t: ^testing.T, words: ^map[string]bool) {
	for i in 0 ..< operator.count() {
		e, ok := operator.at(i)
		testing.expect(t, ok)
		syntax := e.syntax
		for alt in strings.split_iterator(&syntax, "|") {
			rest := strings.trim_space(alt)
			if !strings.has_prefix(rest, "noko ") {continue}
			rest = rest[len("noko "):]
			end := strings.index_byte(rest, ' ')
			word := rest if end < 0 else rest[:end]
			if len(word) > 0 && word[0] != '-' {words[word] = true}
		}
	}
}

service_reserves :: proc(word: string) -> bool {
	for r in SERVICE_RESERVED {
		if r == word {return true}
	}
	return false
}

expect_reserved_words :: proc(t: ^testing.T) {
	dispatch := make(map[string]bool, allocator = context.temp_allocator)
	registry := make(map[string]bool, allocator = context.temp_allocator)
	testing.expect_value(t, add_dispatch_words(&dispatch), 1)
	add_registry_words(t, &registry)
	testing.expect(t, !(DESKTOP_CHILD_WORD in registry), "private desktop child has operator syntax")
	testing.expect(t, !service_reserves(DESKTOP_CHILD_WORD), "private desktop child is in the service reservation list")
	testing.expect(t, len(dispatch) > 0 && len(registry) > 0)
	for word in dispatch {
		testing.expectf(t, service_reserves(word), "dispatched command %q is missing from SERVICE_RESERVED", word)
	}
	for word in registry {
		testing.expectf(t, service_reserves(word), "registered command %q is missing from SERVICE_RESERVED", word)
	}
	for word in ([?]string{LEGACY_WORD, "topic", "events"}) {
		testing.expectf(t, service_reserves(word), "%q must be reserved", word)
	}
	for word, i in SERVICE_RESERVED {
		testing.expectf(t, word == LEGACY_WORD || word in dispatch || word in registry, "%q has no owner", word)
		if i > 0 {testing.expectf(t, SERVICE_RESERVED[i - 1] < word, "%q is out of order or repeated", word)}
	}
	testing.expect(t, len(SERVICE_RESERVED) <= sm.MAX_LIST)
}

// Every public top-level word is reserved, so a plugin can never shadow a public
// command. The word checks hold in every build. A Darwin test build also runs the
// loader refusals, so the named selection of this test exercises them.
@(test)
service_reserved_covers_every_shipped_top_level_command :: proc(t: ^testing.T) {
	expect_reserved_words(t)
	when ODIN_OS == .Darwin && ODIN_TEST {
		expect_reservation_refusals(t)
	}
}

// `gc` is routed outside the operator table, so it needs its own reservation check.
@(test)
service_reserved_keeps_the_gc_command :: proc(t: ^testing.T) {
	found := 0
	for r in SERVICE_RESERVED {
		if r == "gc" {found += 1}
	}
	testing.expect_value(t, found, 1)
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

// In-memory service root, so the loader refusals below need no disk and no host.
@(private = "file")
memory_read :: proc(data: rawptr, rel: string, limit: int, a: mem.Allocator) -> ([]byte, sm.Read_Status) {
	files := (^map[string]string)(data)
	text, found := files[rel]
	if !found {return nil, .Missing}
	if len(text) > limit {return nil, .Too_Large}
	bytes, err := make([]byte, len(text), a)
	if err != nil {return nil, .Out_Of_Memory}
	copy(bytes, text)
	return bytes, .Ok
}

// The host pin map with the given package digest.
@(private = "file")
memory_pins :: proc(digest: sm.Digest) -> string {
	HEAD :: `{"version":1,"sources":[{"key":"local","kind":"local","dir":"local"},` +
	`{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","digest":"`
	digits := "0123456789abcdef"
	hex: [2 * len(sm.Digest)]u8
	for v, i in digest {
		hex[2 * i] = digits[v >> 4]
		hex[2 * i + 1] = digits[v & 15]
	}
	return strings.concatenate({HEAD, string(hex[:]), `"}]}`}, context.temp_allocator)
}

// One package action and one local command with the given spellings, loaded and
// compiled with the shipped reservation list.
@(private = "file")
expect_plugin_spelling :: proc(t: ^testing.T, command, alias, workflow: string, want: sm.Source_Error, want_detail: sm.Error) {
	INDEX_HEAD :: `{"version":1,"package_root":"pkg","local_root":"local","sources":[` +
	`{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","operations":[{"kind":"action","name":"fetch","input":"a","output":"b"}]},` +
	`{"key":"local","kind":"local","dir":"local","id":"local","version":"0.1.0","operations":[{"kind":"command","name":"`
	INDEX_TAIL :: `","input":"a","output":"b"}]}]}`

	package_text := "id = \"acme\"\nversion = \"1.2.0\"\n\n[[actions]]\nname = \"fetch\"\nentrypoint = \"bin/fetch\"\nscopes = [\"read\"]\n"
	if workflow != "" {package_text = fmt.tprintf("%sworkflows = [\"%s\"]\n", package_text, workflow)}
	local_text := fmt.tprintf("id = \"local\"\nversion = \"0.1.0\"\n\n[[commands]]\nname = \"%s\"\nentrypoint = \"bin/go\"\nscopes = [\"read\"]\n", command)
	if alias != "" {local_text = fmt.tprintf("%saliases = [\"%s\"]\n", local_text, alias)}

	files := make(map[string]string, allocator = context.temp_allocator)
	files[sm.INDEX_NAME] = strings.concatenate({INDEX_HEAD, command, INDEX_TAIL}, context.temp_allocator)
	files[sm.PINS_NAME] = memory_pins({})
	files["pkg/noko-plugin.toml"] = package_text
	files["pkg/bin/fetch"] = "fetch"
	files["local/noko-plugin.toml"] = local_text
	files["local/bin/go"] = "go"
	fs := sm.Fs{data = &files, read = memory_read}

	// Source errors refuse at load. Every source that loads gets its real pin,
	// so compile refusals cannot come from a digest mismatch.
	loaded, load_error := sm.load(fs, SERVICE_RESERVED[:])
	if load_error == .None {
		digest, found := sm.source_digest_of(loaded.sources, "pkg")
		testing.expect(t, found)
		sm.close_loaded(&loaded)
		files[sm.PINS_NAME] = memory_pins(digest)
	}

	service, err, detail := sm.open_service(fs, .Darwin, SERVICE_RESERVED[:])
	testing.expectf(
		t,
		err == want && detail == want_detail,
		"command %q alias %q workflow %q gave %v %v",
		command, alias, workflow, err, detail,
	)
	if err == .None {sm.close_service(&service)}
}

@(test)
service_rejects_the_private_desktop_child_name :: proc(t: ^testing.T) {
	// Same fixture and slots with valid public service spellings.
	expect_plugin_spelling(t, "collect", "gather", "tidy", .None, .None)
	// The service name grammar rejects the leading underscore at source load.
	expect_plugin_spelling(t, DESKTOP_CHILD_WORD, "", "", .Bad_Value, .None)
	expect_plugin_spelling(t, "collect", DESKTOP_CHILD_WORD, "", .Bad_Value, .None)
	expect_plugin_spelling(t, "collect", "", DESKTOP_CHILD_WORD, .Bad_Value, .None)
}

// `run`, `setup` and `workflow-call` are routed by main.odin, so no plugin may
// spell a command, alias or workflow like them.
@(test)
service_reserved_blocks_integrated_cli_entry_points :: proc(t: ^testing.T) {
	dispatch := make(map[string]bool, allocator = context.temp_allocator)
	testing.expect_value(t, add_dispatch_words(&dispatch), 1)

	// Without this control every refusal below could come from a broken fixture.
	expect_plugin_spelling(t, "collect", "gather", "tidy", .None, .None)

	for word in ([?]string{"run", "setup", "workflow-call"}) {
		testing.expectf(t, word in dispatch, "%q is not routed", word)
		found := 0
		for r in SERVICE_RESERVED {
			if r == word {found += 1}
		}
		testing.expectf(t, found == 1, "%q is reserved %d times", word, found)

		expect_plugin_spelling(t, word, "", "", .Compile, .Reserved_Alias)
		expect_plugin_spelling(t, "collect", word, "", .Compile, .Reserved_Alias)
		expect_plugin_spelling(t, "collect", "", word, .Duplicate, .None)
	}
}
