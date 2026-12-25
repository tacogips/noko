#+test
#+build darwin
package pluginpolicy_local

// Release edits over one synthetic installation under the current directory's
// .raven. Run from a fresh fixture directory that already holds `.raven`.

import "base:runtime"
import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import policy ".."
import reg "../../pluginregistry"

@(private = "file")
ARTIFACT :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
@(private = "file")
RELEASE :: "widget@1.0.0+sha256:" + ARTIFACT
@(private = "file")
MANIFEST :: "id='widget'\nname='Widget'\nversion='1.0.0'\n"

@(private = "file")
World :: struct {
	roots: Roots, // strings live in the temp allocator
}

@(private = "file")
make_dir :: proc(t: ^testing.T, path: string) -> bool {
	c := strings.clone_to_cstring(path, context.temp_allocator)
	return testing.expect(t, posix.mkdir(c, transmute(posix.mode_t)u16(0o700)) == .OK, path)
}

@(private = "file")
put_file :: proc(t: ^testing.T, path, content: string) -> bool {
	c := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(c, {.CREAT, .TRUNC, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0, path) {return false}
	defer posix.close(fd)
	if !testing.expect(t, posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK, path) {return false}
	data := transmute([]u8)content
	return testing.expect(t, posix.write(fd, raw_data(data), uint(len(data))) == len(data), path)
}

@(private = "file")
hex :: proc(data: []u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	b := strings.builder_make(context.temp_allocator)
	for value in sum {fmt.sbprintf(&b, "%02x", value)}
	return strings.to_string(b)
}

@(private = "file")
world :: proc(t: ^testing.T, w: ^World, name: string) -> bool {
	resolved: [posix.PATH_MAX + 1]u8
	got := posix.realpath(".raven", raw_data(resolved[:]))
	if !testing.expect(t, got != nil, "run from a directory holding .raven") {return false}
	root := fmt.tprintf("%s/%s-%d", string(got), name, int(posix.getpid()))
	home := fmt.tprintf("%s/home", root)
	store := fmt.tprintf("%s/.noko/plugins", home)
	installed := fmt.tprintf("%s/installed/widget", store)
	w.roots = {fmt.tprintf("%s/xdg", root), fmt.tprintf("%s/work", root), home}
	for dir in ([]string {
		root, home, w.roots.config_base, w.roots.work, fmt.tprintf("%s/.noko", home), store,
		fmt.tprintf("%s/installed", store), fmt.tprintf("%s/config", store), fmt.tprintf("%s/state", store),
		fmt.tprintf("%s/logs", store), fmt.tprintf("%s/verified-releases", store), installed,
	}) {
		make_dir(t, dir) or_return
	}
	manifest := MANIFEST
	record := fmt.tprintf(
		`{{"enabled":true,"binary_digests":{{}},"trust_tier":"Read","id":"widget","installed_at":"2025-01-02T03:04:05Z",` +
		`"manifest_digest":"%s","root_path":"%s","source_kind":"Installed","source_uri":"https://example.invalid/widget",` +
		`"updated_at":"2025-01-02T03:04:05Z"}}`,
		hex(transmute([]u8)manifest),
		installed,
	)
	tree := reg.single_file_tree_digest("noko-plugin.toml", 0o600, transmute([]u8)manifest)
	sidecar := fmt.tprintf(
		`{{"record":%s,"signature_sha256":"%s","installed_dir_digest":"%s",` +
		`"release_id":{{"registry":"alpha","plugin":"widget","version":"1.0.0","target":"any","artifact_sha256":"%s"}}}}`,
		record,
		ARTIFACT,
		string(tree[:]),
		ARTIFACT,
	)
	put_file(t, fmt.tprintf("%s/.registry.lock", store), "") or_return
	put_file(t, fmt.tprintf("%s/registry.json", store), fmt.tprintf("{{\"records\":[%s],\"version\":1}}\n", record)) or_return
	put_file(t, fmt.tprintf("%s/noko-plugin.toml", installed), manifest) or_return
	return put_file(t, fmt.tprintf("%s/verified-releases/widget.json", store), sidecar)
}

@(private = "file")
edit :: proc(w: ^World, r: policy.Request, a := context.allocator) -> (policy.Refusal, Error) {
	s, e := prepare(w.roots, .User, a)
	if e != .None {return .None, e}
	defer destroy_snapshot(&s)
	return commit(w.roots, r, s, a)
}

@(private = "file")
config_text :: proc(t: ^testing.T, w: ^World) -> string {
	s, e := prepare(w.roots, .User, context.allocator)
	testing.expect_value(t, e, Error.None)
	defer destroy_snapshot(&s)
	return strings.clone(s.stamp.content, context.temp_allocator)
}

@(private = "file")
egress :: proc(hosts: []string) -> policy.Request {
	return {op = .Set_Egress, has_release = true, operand = RELEASE, hosts = hosts}
}

@(private = "file")
sandbox :: proc(revoke: bool) -> policy.Request {
	return {op = .Set_Sandbox, has_release = true, enabled = revoke, operand = RELEASE}
}

@(test)
grants_persist_and_revoke_by_key :: proc(t: ^testing.T) {
	w: World
	if !world(t, &w, "grant") {return}
	refusal, e := edit(&w, sandbox(false))
	testing.expect_value(t, refusal, policy.Refusal.None)
	testing.expect_value(t, e, Error.None)
	refusal, e = edit(&w, egress({"B.Example.Test", "a.example.test"}))
	testing.expect_value(t, refusal, policy.Refusal.None)
	testing.expect_value(t, e, Error.None)
	both := config_text(t, &w)
	for part in ([]string {
		"unsandboxed_releases", "egress_releases", `kind = "unsandboxed"`, `kind = "egress"`,
		`egress_hosts = ["a.example.test", "b.example.test"]`,
	}) {
		testing.expect(t, strings.contains(both, part), part)
	}
	shown, show_err := show(w.roots, context.allocator)
	testing.expect_value(t, show_err, Error.None)
	delete(shown)

	refusal, e = edit(&w, sandbox(true))
	testing.expect_value(t, refusal, policy.Refusal.None)
	testing.expect_value(t, e, Error.None)
	left := config_text(t, &w)
	testing.expect(t, strings.contains(left, "unsandboxed_releases = []"), left)
	testing.expect(t, strings.contains(left, `kind = "egress"`), left)
	refusal, e = edit(&w, sandbox(true))
	testing.expect_value(t, refusal, policy.Refusal.Sandbox_Revocation)
	testing.expect_value(t, config_text(t, &w), left)
}

@(test)
allocation_failure_never_adds_consent :: proc(t: ^testing.T) {
	w: World
	if !world(t, &w, "grant-memory") {return}
	completed := false
	for budget in 0 ..< 2000 {
		failing := Release_Failing{context.allocator, budget}
		a := runtime.Allocator{release_failing_proc, &failing}
		refusal, e := edit(&w, sandbox(false), a)
		// A failed reread after the rename is reported as uncertain.
		if e == .Uncertain {testing.expect(t, config_text(t, &w) != "")}
		if (refusal == .None && e == .None) || e == .Uncertain {
			completed = true
			break
		}
		testing.expect_value(t, config_text(t, &w), "")
	}
	testing.expect(t, completed)
}

@(private = "file")
Release_Failing :: struct {
	parent: runtime.Allocator,
	left:   int,
}

@(private = "file")
release_failing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Release_Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.parent.procedure(f.parent.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
receipt_collections_reject_legacy_and_ambiguous_entries :: proc(t: ^testing.T) {
	entry := "[[plugin.exec.unsandboxed_releases]]\napproved_at = \"2025-01-02T03:04:05Z\"\n" +
		"installed_dir_digest = \"" + ARTIFACT + "\"\nkind = \"unsandboxed\"\n" +
		"[plugin.exec.unsandboxed_releases.release_id]\nartifact_sha256 = \"" + ARTIFACT + "\"\n" +
		"plugin = \"widget\"\nregistry = \"alpha\"\ntarget = \"any\"\nversion = \"1.0.0\"\n"
	read :: proc(text: string) -> Error {
		doc, parsed := parse_document(text, context.allocator)
		if parsed != .None {return parsed}
		defer destroy_table(doc, context.allocator)
		settings, e := extract(doc, context.allocator)
		policy.destroy_settings(&settings, context.allocator)
		return e
	}
	testing.expect_value(t, read(entry), Error.None)
	testing.expect_value(t, read("[plugin.exec]\nunsandboxed_releases = []\negress_releases = []\n"), Error.None)
	for text in ([]string {
		"[plugin.exec]\nunsandboxed_releases = [\"" + RELEASE + "\"]\n",
		"[[plugin.exec.egress_releases]]\n",
		fmt.tprintf("%s%s", entry, entry),
	}) {
		testing.expect_value(t, read(text), Error.Invalid_Receipt)
	}
	for text in ([]string {
		fmt.tprintf("[plugin.exec]\nunsandboxed_releases = []\n%s", entry),
		"[[plugin.exec.other]]\n",
		"[[plugin.other.egress_releases]]\n",
	}) {
		testing.expect_value(t, read(text), Error.Invalid_Document)
	}
}

when FAULTS {
	@(private = "file")
	swapped_manifest: cstring

	@(test)
	failed_grant_publication_preserves_or_reports :: proc(t: ^testing.T) {
		w: World
		if !world(t, &w, "grant-faults") {return}
		for fault in ([]Fault{.Write, .File_Sync, .Rename}) {
			inject_fault(fault)
			_, e := edit(&w, sandbox(false))
			testing.expect_value(t, e, Error.IO)
			testing.expect_value(t, config_text(t, &w), "")
		}
		// Evidence that changes after staging cancels the publication.
		swapped_manifest = strings.clone_to_cstring(
			fmt.tprintf("%s/.noko/plugins/installed/widget/noko-plugin.toml", w.roots.home),
			context.temp_allocator,
		)
		commit_hook = proc() {
			_ = posix.chmod(swapped_manifest, transmute(posix.mode_t)u16(0o400))
		}
		_, stale := edit(&w, sandbox(false))
		commit_hook = nil
		testing.expect_value(t, stale, Error.Stale)
		testing.expect_value(t, config_text(t, &w), "")
		_ = posix.chmod(swapped_manifest, transmute(posix.mode_t)u16(0o600))

		for fault in ([]Fault{.Dir_Sync, .Reopen}) {
			inject_fault(fault)
			_, e := edit(&w, egress({"a.example.test"}))
			testing.expect_value(t, e, Error.Uncertain)
			testing.expect(t, strings.contains(config_text(t, &w), `kind = "egress"`))
		}
	}
}
