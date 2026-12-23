#+build darwin
#+test
package main

// The joined command set: the gc and loop words are reserved against plugins by
// the real loader, a malformed gc tail stops before storage, and the routed loop
// reader refuses before it touches its source
// (docs/migration/noko-joined-runtime-contracts.md).

import loopcli "../../loopcli"
import runhost "../../runhost"
import sm "../../servicemanifest"
import local "../../servicemanifest/local"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
MERGED_DIRS := [?]string{"pkg", "pkg/bin", "local", "local/bin"}

@(private = "file")
MERGED_FILES := [?]string{sm.INDEX_NAME, sm.PINS_NAME, "pkg/noko-plugin.toml", "pkg/bin/fetch", "local/noko-plugin.toml", "local/bin/run"}

@(private = "file")
merged_path :: proc(root, rel: string) -> cstring {
	return fmt.ctprintf("%s/%s", root, rel)
}

// A private directory under the resolved temporary base, because the root opener
// refuses links.
@(private = "file")
merged_temp :: proc(t: ^testing.T, template: ^[posix.PATH_MAX + 1]u8) -> string {
	base := posix.getenv("TMPDIR")
	if base == nil {base = "/tmp"}
	resolved: [posix.PATH_MAX + 1]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil {testing.fail_now(t, "cannot resolve the temporary directory")}
	fmt.bprintf(template[:posix.PATH_MAX], "%s/noko-merged.XXXXXX", cstring(raw_data(resolved[:])))
	if posix.mkdtemp(raw_data(template[:])) == nil {testing.fail_now(t, "cannot create the private directory")}
	return string(cstring(raw_data(template[:])))
}

@(private = "file")
merged_mkdir :: proc(t: ^testing.T, root, rel: string) {
	testing.expect(t, posix.mkdir(merged_path(root, rel), transmute(posix.mode_t)u16(0o700)) == .OK)
}

@(private = "file")
merged_put :: proc(t: ^testing.T, root, rel, text: string) {
	fd := posix.open(merged_path(root, rel), {.WRONLY, .CREAT, .TRUNC}, transmute(posix.mode_t)u16(0o600))
	testing.expectf(t, fd >= 0, "cannot create %q", rel)
	if fd < 0 {return}
	defer posix.close(fd)
	testing.expect(t, int(posix.write(fd, raw_data(text), uint(len(text)))) == len(text))
}

// The whole of a small fixture file, in the temporary allocator.
@(private = "file")
merged_get :: proc(t: ^testing.T, root, rel: string) -> string {
	fd := posix.open(merged_path(root, rel), {})
	testing.expectf(t, fd >= 0, "cannot open %q", rel)
	if fd < 0 {return ""}
	defer posix.close(fd)
	buffer := make([]u8, 4096, context.temp_allocator)
	n := int(posix.read(fd, raw_data(buffer), uint(len(buffer))))
	testing.expect(t, n >= 0 && n < len(buffer))
	return string(buffer[:max(n, 0)])
}

// One package action and one local command with the case's spellings.
@(private = "file")
merged_render :: proc(t: ^testing.T, root: string, item: Merged_Case) {
	INDEX_HEAD :: `{"version":1,"package_root":"pkg","local_root":"local","sources":[` +
	`{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","operations":[{"kind":"action","name":"fetch","input":"a","output":"b"}]},` +
	`{"key":"local","kind":"local","dir":"local","id":"local","version":"0.1.0","operations":[{"kind":"command","name":"`
	INDEX_TAIL :: `","input":"a","output":"b"}]}]}`
	index := strings.concatenate({INDEX_HEAD, item.command, INDEX_TAIL}, context.temp_allocator)

	package_text := "id = \"acme\"\nversion = \"1.2.0\"\n\n[[actions]]\nname = \"fetch\"\nentrypoint = \"bin/fetch\"\nscopes = [\"read\"]\n"
	if item.workflow != "" {package_text = fmt.tprintf("%sworkflows = [\"%s\"]\n", package_text, item.workflow)}
	local_text := fmt.tprintf("id = \"local\"\nversion = \"0.1.0\"\n\n[[commands]]\nname = \"%s\"\nentrypoint = \"bin/run\"\nscopes = [\"read\"]\n", item.command)
	if item.alias != "" {local_text = fmt.tprintf("%saliases = [\"%s\"]\n", local_text, item.alias)}

	merged_put(t, root, sm.INDEX_NAME, index)
	merged_put(t, root, "pkg/noko-plugin.toml", package_text)
	merged_put(t, root, "pkg/bin/fetch", "fetch")
	merged_put(t, root, "local/noko-plugin.toml", local_text)
	merged_put(t, root, "local/bin/run", "run")
}

// The host pin map with the given package digest.
@(private = "file")
merged_pin :: proc(t: ^testing.T, root: string, digest: sm.Digest) {
	HEAD :: `{"version":1,"sources":[{"key":"local","kind":"local","dir":"local"},` +
	`{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","digest":"`
	digits := "0123456789abcdef"
	hex: [2 * len(sm.Digest)]u8
	for v, i in digest {
		hex[2 * i] = digits[v >> 4]
		hex[2 * i + 1] = digits[v & 15]
	}
	merged_put(t, root, sm.PINS_NAME, strings.concatenate({HEAD, string(hex[:]), `"}]}`}, context.temp_allocator))
}

@(private = "file")
Merged_Case :: struct {
	command, alias, workflow: string,
	code:                     string,
	err:                      sm.Source_Error,
	detail:                   sm.Error,
}

@(private = "file")
merged_expect :: proc(t: ^testing.T, root: string, item: Merged_Case) {
	merged_render(t, root, item)
	merged_pin(t, root, {})

	opened, rerr := local.open_root(root)
	testing.expect_value(t, rerr, sm.Source_Error.None)
	if rerr != .None {return}
	defer local.close_root(&opened)

	// A workflow collision refuses at load, so only a loadable set gets its real pin.
	loaded, lerr := sm.load(local.fs(&opened), SERVICE_RESERVED[:])
	if lerr == .None {
		digest, found := sm.source_digest_of(loaded.sources, "pkg")
		testing.expect(t, found)
		sm.close_loaded(&loaded)
		merged_pin(t, root, digest)
	}

	direct, err, detail := sm.open_service(local.fs(&opened), .Darwin, SERVICE_RESERVED[:])
	testing.expectf(t, err == item.err && detail == item.detail, "%v gave %v %v", item, err, detail)
	if err == .None {sm.close_service(&direct)}

	svc: sm.Service
	code := service_serve_load(root, &svc)
	testing.expectf(t, code == item.code, "%v gave code %q", item, code)
	if code == "" {sm.close_service(&svc)}
}

@(test)
merged_gc_and_loop_words_refuse_plugins :: proc(t: ^testing.T) {
	template: [posix.PATH_MAX + 1]u8
	root := merged_temp(t, &template)
	defer {
		for rel in MERGED_FILES {posix.unlink(merged_path(root, rel))}
		#reverse for rel in MERGED_DIRS {posix.rmdir(merged_path(root, rel))}
		posix.rmdir(fmt.ctprintf("%s", root))
	}
	for rel in MERGED_DIRS {merged_mkdir(t, root, rel)}

	// Without this control every refusal below could come from a broken fixture.
	merged_expect(t, root, {command = "collect", alias = "gather", workflow = "tidy", code = "", err = .None, detail = .None})
	words := [?]string{"gc", "loop"}
	for word in words {
		merged_expect(t, root, {command = word, code = "compile", err = .Compile, detail = .Reserved_Alias})
		merged_expect(t, root, {command = "collect", alias = word, code = "compile", err = .Compile, detail = .Reserved_Alias})
		merged_expect(t, root, {command = "collect", workflow = word, code = "source", err = .Duplicate, detail = .None})
	}
}

// gc_main writes to the process descriptors, so it runs in a child whose stdout
// and stderr are private files. The test runner's own streams stay untouched.
@(test)
merged_gc_refuses_a_bad_tail_without_side_effects :: proc(t: ^testing.T) {
	DIRS := [?]string{"project", "project/.noko", "project/.noko/logs"}
	FILES := [?]string{"project/.noko/logs/old.log", "out", "err"}
	template: [posix.PATH_MAX + 1]u8
	root := merged_temp(t, &template)
	defer {
		for rel in FILES {posix.unlink(merged_path(root, rel))}
		#reverse for rel in DIRS {posix.rmdir(merged_path(root, rel))}
		posix.rmdir(fmt.ctprintf("%s", root))
	}
	for rel in DIRS {merged_mkdir(t, root, rel)}
	merged_put(t, root, "project/.noko/logs/old.log", "kept\n")

	out := posix.open(merged_path(root, "out"), {.WRONLY, .CREAT, .TRUNC}, transmute(posix.mode_t)u16(0o600))
	err := posix.open(merged_path(root, "err"), {.WRONLY, .CREAT, .TRUNC}, transmute(posix.mode_t)u16(0o600))
	defer {
		posix.close(out)
		posix.close(err)
	}
	if !testing.expect(t, out >= 0 && err >= 0) {return}
	args := [?]string{"--scope", "project", "--working-dir", fmt.tprintf("%s/project", root), "--output", "yaml"}

	pid := posix.fork()
	if !testing.expect(t, pid >= 0) {return}
	if pid == 0 {
		if posix.dup2(out, 1) < 0 || posix.dup2(err, 2) < 0 {posix._exit(126)}
		posix._exit(c.int(gc_main(args[:])))
	}
	status: c.int
	testing.expect_value(t, posix.waitpid(pid, &status, {}), pid)
	testing.expect(t, posix.WIFEXITED(status))
	testing.expect_value(t, posix.WEXITSTATUS(status), 2)
	testing.expect_value(t, merged_get(t, root, "out"), "")
	// The usage text separates the grammar refusal from the later exit 2 refusals.
	testing.expect_value(t, merged_get(t, root, "err"), "noko: error: gc: usage: " + GC_USAGE + "\n")
	testing.expect_value(t, merged_get(t, root, "project/.noko/logs/old.log"), "kept\n")
}

@(private = "file")
Merged_Source :: struct {
	opens, loads, confirms, closes: int,
}

// A source whose open always fails, counting every callback it receives.
@(private = "file")
merged_source :: proc(counts: ^Merged_Source) -> loopcli.Source {
	return {
		ctx = counts,
		open = proc(ctx: rawptr, root: string) -> bool {
			(^Merged_Source)(ctx).opens += 1
			return false
		},
		load = proc(ctx: rawptr, grant: loopcli.Grant, out: ^loopcli.Facts) -> bool {
			(^Merged_Source)(ctx).loads += 1
			return false
		},
		confirm = proc(ctx: rawptr) -> bool {
			(^Merged_Source)(ctx).confirms += 1
			return false
		},
		close = proc(ctx: rawptr) -> bool {
			(^Merged_Source)(ctx).closes += 1
			return false
		},
	}
}

@(test)
merged_loop_reads_refuse_before_the_source :: proc(t: ^testing.T) {
	GRANT :: "1:1:0000000000000000000000000000000000000000000000000000000000000000"
	bad := [?]string{"status", "--root", "/noko-merged-absent", "--run", "1", "--output", "yaml"}
	yaml := [?]string{"status", "--root", "/noko-merged-absent", "1", "--run", GRANT, "--output", "yaml"}
	valid := [?]string{"status", "--root", "/noko-merged-absent", "1", "--run", GRANT, "--output", "json"}
	baseline := [?]string{"baseline"}
	unknown := [?]string{"collect"}
	testing.expect(t, loopcli.routed(bad[:]))
	testing.expect(t, !loopcli.routed(baseline[:]))
	testing.expect(t, !loopcli.routed(unknown[:]))

	checks := loopcli.Host_Checks{root_ok = runhost.root_spelling_ok, run_id = runhost.canonical_run_id}
	out, out_error := make([]u8, loopcli.OUTPUT_CAP, context.allocator)
	if !testing.expect_value(t, out_error, runtime.Allocator_Error.None) {return}
	defer delete(out)

	// The second tail differs from the admitted one only in its output spelling.
	for tail in ([2][]string{bad[:], yaml[:]}) {
		counts: Merged_Source
		refused := loopcli.dispatch(tail, checks, merged_source(&counts), out, context.allocator)
		testing.expect_value(t, refused.code, 2)
		testing.expect_value(t, refused.diag, loopcli.DIAG_USAGE)
		testing.expect_value(t, refused.n, 0)
		testing.expect_value(t, counts, Merged_Source{})
	}

	counts: Merged_Source
	failed := loopcli.dispatch(valid[:], checks, merged_source(&counts), out, context.allocator)
	testing.expect_value(t, failed.code, 1)
	testing.expect_value(t, failed.diag, loopcli.DIAG_READ)
	testing.expect_value(t, failed.n, 0)
	testing.expect_value(t, counts, Merged_Source{opens = 1})
}
