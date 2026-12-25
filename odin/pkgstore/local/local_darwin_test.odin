#+test
#+build darwin
package pkgstore_local

// Encodings and path rules that pkgcli and the acceptance script rely on. The
// expected texts are written here by hand.

import vmem "core:mem/virtual"
import "core:testing"

@(private = "file")
DIGEST :: "sha256:0000000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
LOCK :: `{"lockfileVersion":1,"generatedBy":"noko","packages":{"b":{"name":"b","version":"1","kind":"workflow","registry":null,"source":{"kind":"Source","reference":"/s/b"},"integrity":{"format":"noko-pkg-sha256-v1","digest":"` + DIGEST + `"},"dependencies":["z","a"]}}}`

@(test)
canonical_json_sorts_keys_and_escapes_controls :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	o, ok := parse_document(transmute([]u8)string(`{"b":[true,null,2],"a":"q\"\n\u0001é"}`))
	testing.expect(t, ok)
	testing.expect_value(t, canonical(o), `{"a":"q\"\n\u0001é","b":[true,null,2]}`)
	for bad in ([]string{`{"a":1`, `{"a":1,"a":2}`, `[1]`, ``}) {
		_, accepted := parse_document(transmute([]u8)bad)
		testing.expect(t, !accepted)
	}
}

@(test)
lock_entries_keep_fields_and_normalize_the_fingerprint :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	root, ok := parse_document(transmute([]u8)string(LOCK))
	testing.expect(t, ok)
	packages := object_member(root, "packages")
	entry, good := lock_entry("b", packages["b"])
	testing.expect(t, good)
	testing.expect(t, len(entry.dependencies) == 2 && entry.dependencies[0] == "a")
	// Nulls are dropped, lists sorted and the algorithm and plugins defaulted.
	expected := `{"dependencies":["a","z"],"integrity":{"algorithm":"sha256","digest":"` + DIGEST + `","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"b","plugins":[],"source":{"kind":"Source","reference":"/s/b"},"version":"1"}`
	testing.expect_value(t, canonical(entry_fingerprint(entry)), canonical(digest_values(expected)))
	_, renamed := lock_entry("c", packages["b"])
	testing.expect(t, !renamed)
}

@(test)
checkout_destinations_never_reach_the_store :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	env := Env{cwd = "/w/p", home = "/w/h"}
	project, _ := scope_paths(env, SCOPE_PROJECT)
	testing.expect(t, destination_allowed(env, project, "/w/p/copy"))
	testing.expect(t, destination_allowed(env, project, "/w/other"))
	for refused in ([]string{"/w/p", "/w", "/", "/w/p/.noko", "/w/p/.noko/packages/x", "/w/h/.noko/x"}) {
		testing.expectf(t, !destination_allowed(env, project, refused), "accepted %s", refused)
	}
	testing.expect_value(t, lexical("/w/p", "a/./b/../c"), "/w/p/a/c")
	testing.expect(t, within("/a", "/a/b") && !within("/a", "/ab"))
}

@(test)
github_entries_record_branch_and_revision :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	revision :: "0123456789012345678901234567890123456789"
	reference :: "https://github.com/owner/repo.git/tree/main/pkg/sub"
	entry := new_entry("tool", "1.0.0", DIGEST, "", KIND_GITHUB, reference, {}, revision, "main")
	expected := `{"branch":"main","dependencies":[],"integrity":{"algorithm":"sha256","digest":"` + DIGEST + `","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"tool","plugins":[],"source":{"gitRevision":"` + revision + `","kind":"GitHub","reference":"` + reference + `"},"version":"1.0.0"}`
	testing.expect_value(t, canonical(entry.raw), expected)

	read, good := lock_entry("tool", entry.raw)
	testing.expect(t, good)
	testing.expect_value(t, read.revision, revision)
	testing.expect_value(t, read.branch, "main")

	plain := new_entry("tool", "1.0.0", DIGEST, "", KIND_SOURCE, "/s", {})
	_, has_branch := plain.raw["branch"]
	_, has_revision := object_member(plain.raw, "source")["gitRevision"]
	testing.expect(t, !has_branch && !has_revision)

	w := Work{env = Env{cwd = "/w"}}
	testing.expect(t, names_source(&w, read, "https://github.com/owner/repo/tree/main/pkg/sub"))
	testing.expect(t, names_source(&w, read, reference))
	testing.expect(t, !names_source(&w, read, "https://github.com/owner/repo/tree/dev/pkg/sub"))
	testing.expect(t, !names_source(&w, read, "/s"))
}
