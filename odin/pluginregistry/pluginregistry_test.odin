#+test
package pluginregistry

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
STORE :: "/fx/.noko/plugins"

// Spaced, unsorted and using the tier alias and omitted members on purpose.
@(private = "file")
DOCUMENT :: `{ "version": 1, "records": [
 {"enabled": true, "trust_tier": "Admin", "trust_tier_migrated": true, "id": "zeta",
  "installed_at": "2025-01-02T03:04:05Z", "manifest_digest": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "root_path": "/fx/.noko/plugins/installed/zeta", "source_kind": "Installed",
  "source_uri": "https://example.invalid/z", "updated_at": "2025-01-02T03:04:05.5+00:00"},
 {"enabled": true, "binary_digests": {"/fx/b a": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}, "trust_tier": "Read", "id": "alpha",
  "installed_at": "2025-01-02T03:04:05Z", "manifest_digest": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
  "root_path": "/fx/a b", "source_kind": "Linked",
  "source_uri": "file:///fx/a%20b", "updated_at": "2025-01-02T03:04:05Z"}
]}`

@(private = "file")
refuse_admission :: proc(user: rawptr, record: ^Record) -> (string, Status) {
	return "", .Unsupported
}

@(test)
decode_and_change_preserve_opaque_members :: proc(t: ^testing.T) {
	doc, status := decode(DOCUMENT, STORE, context.allocator)
	testing.expect_value(t, status, Status.Ok)
	if status != .Ok {return}
	defer destroy_document(&doc)
	at, ok := parse_instant("2025-02-03T04:05:06Z")
	testing.expect(t, ok)
	changed, toggled := toggle(&doc, "alpha", false, at, false, refuse_admission, nil)
	testing.expect(t, changed)
	testing.expect_value(t, toggled, Status.Ok)
	data, encoded := encode(&doc, context.allocator)
	testing.expect_value(t, encoded, Status.Ok)
	if encoded != .Ok {return}
	defer delete(data)
	text := string(data[:])
	testing.expect(t, strings.has_prefix(text, `{"records":[{"enabled":false,"binary_digests":{"/fx/b a":"bbbb`))
	testing.expect(t, strings.contains(text, `"updated_at":"2025-02-03T04:05:06Z"},{"enabled":true,"trust_tier":"Admin","trust_tier_migrated":true,"id":"zeta"`))
	testing.expect(t, strings.has_suffix(text, `"updated_at":"2025-01-02T03:04:05.5+00:00"}],"version":1}` + "\n"))
}

@(test)
refusals_leave_the_record :: proc(t: ^testing.T) {
	doc, status := decode(DOCUMENT, STORE, context.allocator)
	testing.expect_value(t, status, Status.Ok)
	if status != .Ok {return}
	defer destroy_document(&doc)
	early, _ := parse_instant("2024-01-01T00:00:00Z")
	_, stale := toggle(&doc, "alpha", false, early, false, refuse_admission, nil)
	testing.expect_value(t, stale, Status.Stale_Clock)
	_, unsupported := toggle(&doc, "alpha", true, early, false, refuse_admission, nil)
	testing.expect_value(t, unsupported, Status.Unsupported)
	_, journal := toggle(&doc, "alpha", false, early, true, refuse_admission, nil)
	testing.expect_value(t, journal, Status.Journal)
	testing.expect(t, find_visible(&doc, "alpha").enabled)
	testing.expect(t, !find_visible(&doc, "alpha").rewritten)
}

@(test)
grammar_and_fields :: proc(t: ^testing.T) {
	r, ok := parse_args({"enable", "--scope", "project", "a", "--working-dir", "w", "--scope", "project"})
	testing.expect(t, ok && r.scope == .Project && r.id == "a" && r.working_dir == "w")
	for argv in ([?][]string{{"list", "--state", "enabled"}, {"enable", "a", "--scope", "user", "--scope", "project"}, {"log", "--follow"}, {"disable", "--scope=user", "a"}}) {
		_, accepted := parse_args(argv)
		testing.expect(t, !accepted)
	}
	testing.expect(t, valid_source_uri("file:///fx/a%20b"))
	testing.expect(t, !valid_source_uri("file:///fx/a b"))
	testing.expect(t, !valid_source_uri("file:///fx/%2E%2E/b"))
	testing.expect(t, !valid_source_uri("https://user@example.invalid/x"))
	testing.expect(t, !valid_path("/a//b") && !valid_path("/") && !valid_path("/a/../b"))
	_, leap := parse_instant("2024-02-29T00:00:00Z")
	_, common := parse_instant("2025-02-29T00:00:00Z")
	testing.expect(t, leap && !common)
	testing.expect(t, valid_semver("1.0.0-rc.1+b.01") && !valid_semver("01.0.0") && !valid_semver("1.0"))
}

@(test)
duplicates_and_versions_are_refused :: proc(t: ^testing.T) {
	Case :: struct {
		text:   string,
		status: Status,
	}
	cases := [?]Case {
		{`{"records":[],"version":2}`, .Unsupported_Version},
		{`{"records":[],"version":1,"extra":0}`, .Invalid_Document},
		{`{"records":[],"records":[],"version":1}`, .Invalid_Document},
		{`{"records":[{"a":{"x":1,"\u0078":2}}],"version":1}`, .Invalid_Document},
		{`{"records":[],"version":1}x`, .Invalid_Document},
	}
	for c in cases {
		doc, status := decode(c.text, STORE, context.allocator)
		testing.expect_value(t, status, c.status)
		if status == .Ok {destroy_document(&doc)}
	}
}

@(private = "file")
SIDECAR :: `{"record": {"enabled": true, "id": "alpha", "installed_at": "2025-01-02T03:04:05Z",
 "manifest_digest": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
 "root_path": "/fx/a b", "source_kind": "Linked", "source_uri": "file:///fx/a%20b",
 "updated_at": "2025-01-02T03:04:05Z"},
 "signature_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
 "installed_dir_digest": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
 "release_id": {"registry": "r", "plugin": "alpha", "version": "1.0.0", "target": "any",
 "artifact_sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}`

@(private = "file")
empty_document_value :: proc(t: ^testing.T, doc: Document) {
	testing.expect(t, doc.records == nil)
	testing.expect(t, raw_data(doc.text) == nil && len(doc.text) == 0)
	testing.expect_value(t, doc.src, "")
	testing.expect(t, doc.allocator.procedure == nil)
}

@(test)
failed_codecs_return_nothing :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	a := mem.tracking_allocator(&track)

	// The last record is refused after the earlier one was decoded.
	broken, _ := strings.replace_all(DOCUMENT, "cccccccc", "zzzzzzzz", context.temp_allocator)
	refused, status := decode(broken, STORE, a)
	testing.expect_value(t, status, Status.Invalid_Document)
	empty_document_value(t, refused)
	destroy_document(&refused)

	bad_sidecar, _ := strings.replace_all(SIDECAR, `"signature_sha256": "aaaaaaaa`, `"signature_sha256": "zzzzzzzz`, context.temp_allocator)
	verified, read := decode_verified(bad_sidecar, STORE, a)
	testing.expect_value(t, read, Status.Invalid_Document)
	testing.expect(t, raw_data(verified.text) == nil && verified.tree_digest == "" && verified.record.id == "")
	destroy_verified(&verified)

	good_sidecar, healthy_read := decode_verified(SIDECAR, STORE, a)
	testing.expect_value(t, healthy_read, Status.Ok)
	testing.expect_value(t, good_sidecar.identity.plugin, "alpha")
	testing.expect_value(t, good_sidecar.record.id, "alpha")
	destroy_verified(&good_sidecar)

	// A replaced member can make the written form larger than a document may be.
	doc, decoded := decode(DOCUMENT, STORE, a)
	testing.expect_value(t, decoded, Status.Ok)
	if decoded != .Ok {return}
	huge := make([]u8, MAX_DOCUMENT_BYTES, context.allocator)
	defer delete(huge)
	for &c in huge {c = 'p'}
	kept := doc.records[0].root_path
	doc.records[0].root_path = string(huge)
	doc.records[0].replaced = {.Root_Path}
	data, encoded := encode(&doc, a)
	testing.expect_value(t, encoded, Status.Limit)
	testing.expect(t, raw_data(data) == nil && len(data) == 0)
	delete(data)

	doc.records[0].root_path = kept
	doc.records[0].replaced = {}
	data, encoded = encode(&doc, a)
	testing.expect_value(t, encoded, Status.Ok)
	again, reread := decode(string(data[:]), STORE, a)
	testing.expect_value(t, reread, Status.Ok)
	destroy_document(&again)
	delete(data)
	destroy_document(&doc)

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}
