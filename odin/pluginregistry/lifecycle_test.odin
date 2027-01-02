#+test
package pluginregistry

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
ROOT :: "/fx/.noko/plugins"

@(private = "file")
DIGEST :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

@(private = "file")
NEXT_DIGEST :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

@(private = "file")
intent_of :: proc(verb: Op, id, digest: string) -> Intent {
	at, _ := parse_instant("2025-02-03T04:05:06Z")
	return Intent {
		verb = verb,
		id = id,
		candidate = {id = id, digest = digest, root_path = "/fx/src \"q\"", source_uri = "file:///fx/src%20%22q%22"},
		managed = "/fx/.noko/plugins/installed/fixture",
		current = true,
		now = at,
	}
}

// Decide on the decoded text and return the published text.
@(private = "file")
publish_intent :: proc(t: ^testing.T, text: string, intent: Intent) -> (string, bool, Status) {
	doc := empty_document(context.allocator)
	if text != "" {
		decoded, status := decode(text, ROOT, context.allocator)
		testing.expect_value(t, status, Status.Ok)
		doc = decoded
	}
	defer destroy_document(&doc)
	changed, status := decide(&doc, intent, false)
	if status != .Ok {return "", changed, status}
	data, encoded := encode(&doc, context.allocator)
	testing.expect_value(t, encoded, Status.Ok)
	defer delete(data)
	return strings.clone(string(data[:]), context.temp_allocator), changed, status
}

@(test)
installation_update_and_trust_bind_one_identity :: proc(t: ^testing.T) {
	install := intent_of(.Install, "fixture", DIGEST)
	install.tier, install.explicit, install.confirmed = .Emit, true, true
	first, changed, status := publish_intent(t, "", install)
	testing.expect(t, changed && status == .Ok)
	testing.expect(t, strings.contains(first, `"trust_tier":"Emit"`))
	testing.expect(t, strings.contains(first, `"binary_digests":{}`))
	_, _, again := publish_intent(t, first, intent_of(.Install, "fixture", DIGEST))
	testing.expect_value(t, again, Status.Already_Registered)

	// Identical content still loses the old approval.
	second, updated, ok := publish_intent(t, first, intent_of(.Update, "fixture", DIGEST))
	testing.expect(t, updated && ok == .Ok)
	testing.expect(t, strings.contains(second, `"trust_tier":"Read"`))
	testing.expect(t, strings.contains(second, `"updated_at":"2025-02-03T04:05:06.000000001Z"`))
	_, _, stale := publish_intent(t, second, intent_of(.Update, "fixture", NEXT_DIGEST))
	testing.expect_value(t, stale, Status.Stale_Clock)

	trust := intent_of(.Trust, "fixture", DIGEST)
	trust.tier, trust.explicit, trust.confirmed = .Write, true, true
	third, _, granted := publish_intent(t, second, trust)
	testing.expect_value(t, granted, Status.Ok)
	testing.expect(t, strings.contains(third, `"trust_tier":"Write"`))
	_, repeated, same := publish_intent(t, third, trust)
	testing.expect(t, !repeated && same == .Ok)
	trust.current = false
	_, _, drift := publish_intent(t, third, trust)
	testing.expect_value(t, drift, Status.Mismatch)
	trust.current, trust.confirmed = true, false
	_, _, unconfirmed := publish_intent(t, third, trust)
	testing.expect_value(t, unconfirmed, Status.Unconfirmed)

	removed, gone, done := publish_intent(t, third, intent_of(.Uninstall, "fixture", DIGEST))
	testing.expect(t, gone && done == .Ok)
	testing.expect_value(t, removed, `{"records":[],"version":1}` + "\n")
}

@(test)
kinds_and_remote_records_are_refused :: proc(t: ^testing.T) {
	linked, _, status := publish_intent(t, "", intent_of(.Link, "fixture", DIGEST))
	testing.expect_value(t, status, Status.Ok)
	for verb in ([?]Op{.Uninstall, .Update}) {
		_, _, refused := publish_intent(t, linked, intent_of(verb, "fixture", DIGEST))
		testing.expect_value(t, refused, Status.Wrong_Kind)
	}
	broken := intent_of(.Unlink, "fixture", DIGEST)
	broken.current = false
	_, removed, unlinked := publish_intent(t, linked, broken)
	testing.expect(t, removed && unlinked == .Ok)
	remote, _ := strings.replace_all(linked, "file:///fx/src%20%22q%22", "https://example.invalid/x", context.temp_allocator)
	remote, _ = strings.replace_all(remote, `"source_kind":"Linked"`, `"source_kind":"Installed"`, context.temp_allocator)
	remote, _ = strings.replace_all(remote, `/fx/src \"q\"`, "/fx/.noko/plugins/installed/fixture", context.temp_allocator)
	for verb in ([?]Op{.Uninstall, .Update, .Trust}) {
		_, _, refused := publish_intent(t, remote, intent_of(verb, "fixture", DIGEST))
		testing.expect_value(t, refused, Status.Not_Local)
	}
	_, _, absent := publish_intent(t, linked, intent_of(.Unlink, "other", DIGEST))
	testing.expect_value(t, absent, Status.Not_Registered)
}

@(private = "file")
Budget :: struct {
	left:    int,
	backing: runtime.Allocator,
}

// Refuses every new or grown allocation after the budget is spent.
@(private = "file")
budgeted :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	budget := cast(^Budget)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if budget.left == 0 {return nil, .Out_Of_Memory}
		budget.left -= 1
	}
	return budget.backing.procedure(budget.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
allocation_failures_publish_nothing :: proc(t: ^testing.T) {
	first, _, status := publish_intent(t, "", intent_of(.Link, "fixture", DIGEST))
	testing.expect_value(t, status, Status.Ok)
	succeeded := false
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	for limit in 0 ..< 256 {
		budget := Budget{limit, mem.tracking_allocator(&track)}
		allocator := runtime.Allocator{budgeted, &budget}
		doc, decoded := decode(first, ROOT, allocator)
		if decoded != .Ok {
			testing.expect_value(t, decoded, Status.Memory)
			testing.expect(t, doc.records == nil && raw_data(doc.text) == nil && doc.src == "")
			destroy_document(&doc)
			testing.expect_value(t, len(track.allocation_map), 0)
			continue
		}
		_, decided := decide(&doc, intent_of(.Install, "other", DIGEST), false)
		if decided == .Ok {
			data, encoded := encode(&doc, allocator)
			if encoded == .Ok {
				succeeded = true
				delete(data)
			} else {
				testing.expect_value(t, encoded, Status.Memory)
				testing.expect(t, raw_data(data) == nil && len(data) == 0)
			}
		} else {
			testing.expect_value(t, decided, Status.Memory)
		}
		destroy_document(&doc)
		testing.expect_value(t, len(track.allocation_map), 0)
		if succeeded {break}
	}
	testing.expect(t, succeeded)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
lifecycle_grammar :: proc(t: ^testing.T) {
	r, ok := parse_args({"update", "a", "--trust=emit", "dir", "--yes", "--scope", "user"})
	testing.expect(t, ok && r.id == "a" && r.source == "dir" && r.tier == .Emit && r.explicit && r.confirmed)
	r, ok = parse_args({"trust", "--tier", "read", "a", "--scope", "project"})
	testing.expect(t, ok && r.explicit && !r.confirmed && r.tier == .Read)
	r, ok = parse_args({"search", "--output", "json", "google"})
	testing.expect(t, ok && r.format == .Json && r.query == "google")
	refused := [?][]string {
		{"install", "dir"},
		{"install", "dir", "--scope", "user", "--trust", "read"},
		{"install", "dir", "--scope", "user", "--yes", "--yes"},
		{"link", "dir", "--scope", "user", "--trust", "write", "--trust=emit"},
		{"trust", "a", "--scope", "user"},
		{"update", "--yes", "a", "dir", "--scope", "user"},
		{"unlink", "a", "--yes", "--scope", "user"},
		{"uninstall", "a", "b", "--scope", "user"},
		{"search", "a", "b"},
		{"search", "--"},
		{"link", "", "--scope", "user"},
	}
	for argv in refused {
		_, accepted := parse_args(argv)
		testing.expect(t, !accepted)
	}
}

@(test)
actions_uris_and_search :: proc(t: ^testing.T) {
	header := "id='fixture'\nname='F'\nversion='1.0.0+build.7'\n"
	admitted :: proc(text: string) -> Status {
		_, status := inspect_manifest(transmute([]u8)text)
		return status
	}
	testing.expect_value(t, admitted(strings.concatenate({header, "[[actions]]\nname='b'\n[[actions]]\nname=\"a\"\n"}, context.temp_allocator)), Status.Ok)
	for tail in ([?]string {
			"[[actions]]\n",
			"[[actions]]\nname='a'\n[[actions]]\nname='a'\n",
			"[[actions]]\nname='A'\n",
			"[[actions]]\nname='a'\ncommand='x'\n",
			"[[actions]]\nname='a'\nname='b'\n",
			"[[commands]]\nname='a'\n",
		}) {
		testing.expect_value(t, admitted(strings.concatenate({header, tail}, context.temp_allocator)), Status.Unsupported)
	}
	uri, status := file_uri("/fx/a b%#?", context.allocator)
	defer delete(uri)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, uri, "file:///fx/a%20b%25%23%3F")
	testing.expect(t, valid_source_uri(uri))

	out := make([dynamic]u8)
	defer delete(out)
	testing.expect_value(t, search("", .Text, &out), Status.Ok)
	testing.expect_value(t, string(out[:]), "anydoc\ngmail\ngoogle-analytics\ngoogle-documents\ngoogle-service\nnotion\nwrike\nx\nyoutube\n")
	clear(&out)
	testing.expect_value(t, search("Gmail", .Json, &out), Status.Ok)
	testing.expect_value(t, string(out[:]), `{"plugins":[]}` + "\n")
}
