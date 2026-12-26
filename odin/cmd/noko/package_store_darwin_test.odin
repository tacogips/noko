#+test
package main

import "base:runtime"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:sys/posix"
import "core:slice"
import "core:strings"
import "core:testing"
import pdfcli "../../pdfcli"
import pkgcli "../../pkgcli"
import pkglocal "../../pkgstore/local"
import pkgview "../../pkgview"
import connector_github "../../connectors/github"
import reg "../../pkgregistry"

@(private = "file")
package_store_refuse_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
package_store_claims_exactly_the_eight_verbs :: proc(t: ^testing.T) {
	for verb in ([]string{"install", "ci", "update", "remove", "checkout", "sync", "run", "temp-run"}) {
		testing.expectf(t, package_store_claims(verb), "unclaimed %s", verb)
	}
	for verb in ([]string{"publish", "init", "validate", "list", "status", "pack", "search", "registry", "Run", ""}) {
		testing.expectf(t, !package_store_claims(verb), "claimed %s", verb)
	}
}

@(test)
package_store_parsing_refuses_before_any_effect :: proc(t: ^testing.T) {
	refused := [][]string {
		{"install"},
		{"install", "a", "--source", "b"},
		{"install", "a", "b"},
		{"install", "https://github.com/o/r", "--source", "b"},
		{"checkout", "https://github.com/o/r", "https://github.com/o/s"},
		{"update", "https://github.com/o/r", "--overwrite"},
		{"remove"},
		{"remove", "a", "--overwrite"},
		{"sync", "a"},
		{"sync", "--scope"},
		{"sync", "--scope", "all", "--scope", "user"},
		{"update", "a", "--local-path", "x", "--registry-local-path", "y"},
		{"run", "a", "--output", "table"},
		{"ci", "--claude", "/x"},
		{"run"},
	}
	for args in refused {
		_, usage := package_store_parse(args, context.temp_allocator)
		testing.expectf(t, usage != "", "accepted %v", args)
	}
}

@(private = "file")
Service_Reply :: struct {
	code:     int,
	out, err: string,
}

// The reply the next fake package service call returns.
@(private = "file", thread_local)
service_reply: Service_Reply

@(private = "file")
package_store_fake_service :: proc(args: []string, cwd, home: string, allocator: runtime.Allocator) -> pkgcli.Outcome {
	out, _ := strings.clone(service_reply.out, allocator)
	err, _ := strings.clone(service_reply.err, allocator)
	return {code = service_reply.code, out = out, err = err}
}

@(private = "file")
Nth_Allocator :: struct {
	backing:          mem.Allocator,
	calls, refuse_at: int,
}

@(private = "file")
package_store_refuse_nth :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Nth_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.calls += 1
		if s.calls == s.refuse_at {return nil, .Out_Of_Memory}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

// Both service callbacks as the package store calls them.
@(private = "file")
package_store_service_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	host := Package_Store_Host{command = package_store_fake_service}

	for err in ([]string{"", "package: ", "package: \n"}) {
		service_reply = {code = 1, err = err}
		testing.expect(t, package_verify_service(&host, "project") != "")
		v, problem := package_validate_service(&host, "p")
		testing.expect(t, problem != "" && v == {})
	}
	service_reply = {code = 0}
	testing.expect_value(t, package_verify_service(&host, "project"), "")

	replies := [2]Service_Reply {
		{code = 0, out = `{"name":"n","version":"1","digest":"d"}`},
		{code = 1, err = "package: denied\n"},
	}
	for reply in replies {
		service_reply = reply
		for k in 1 ..< 200 {
			state := Nth_Allocator{backing = context.allocator, refuse_at = k}
			v: pkglocal.Validated
			problem, verified: string
			{
				context.allocator = mem.Allocator{package_store_refuse_nth, &state}
				v, problem = package_validate_service(&host, "p")
				verified = package_verify_service(&host, "project")
			}
			// Never a partial result, and never an empty refusal of a failure.
			if problem != "" {
				testing.expect(t, v == {})
			} else {
				testing.expect(t, reply.code == 0 && v == pkglocal.Validated{"n", "1", "d"})
			}
			testing.expect(t, reply.code == 0 || (problem != "" && verified != ""))
			if state.calls < k {break}
		}
	}
	package_store_snapshot_cases(t)
	package_store_framed_cases(t)
	package_store_download_cases(t)
	package_store_output_cases(t)
}

@(private = "file", thread_local)
download_reply: connector_github.Result

@(private = "file")
package_store_fake_download :: proc(source: reg.Github_Source, revision, path: string) -> connector_github.Result {
	return download_reply
}

// The callback of the command with no memory for any message.
@(private = "file")
package_store_starved_github :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string {
	context.allocator = mem.Allocator{procedure = package_store_refuse_alloc}
	return package_github_service(ctx, source, revision, path)
}

// A download that failed is never read as success, with or without a message.
@(private = "file")
package_store_download_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	host := Package_Store_Host{download = package_store_fake_download}
	source, parsed := reg.parse_github("https://github.com/o/r")
	if !testing.expect(t, parsed) {return}

	// A cloned message, a formatted one with a number and the success control.
	failures := []connector_github.Result{{status = .Not_Found}, {status = .Http, http_status = 500}, {status = .Limited, wait = 3600}, {status = .Unsupported}}
	for reply in failures {
		download_reply = reply
		text := package_github_service(&host, source, "", "p")
		testing.expectf(t, text != "" && text != pkglocal.GITHUB_FAILED, "%v: %q", reply, text)
		testing.expect(t, package_store_starved_github(&host, source, "", "p") != "")
	}
	download_reply = {status = .Ok}
	testing.expect_value(t, package_github_service(&host, source, "", "p"), "")
	testing.expect_value(t, package_store_starved_github(&host, source, "", "p"), "")
	testing.expect_value(t, package_github_download_service(&host, source, "", "p"), pkglocal.Download{})

	// The publication bit survives a callback with no memory for its message.
	download_reply = {status = .File, published = true}
	for starved in ([]bool{false, true}) {
		done: pkglocal.Download
		if starved {
			context.allocator = mem.Allocator{procedure = package_store_refuse_alloc}
			done = package_github_download_service(&host, source, "", "p")
		} else {
			done = package_github_download_service(&host, source, "", "p")
		}
		testing.expectf(t, done.problem != "" && done.published, "%v: %v", starved, done)
	}
	download_reply = {status = .File}
	unpublished := package_github_download_service(&host, source, "", "p")
	testing.expect(t, unpublished.problem != "" && !unpublished.published)

	// The store stops at a refused pinned download, whether or not its message
	// could be made. A lock entry with a commit is replayed, so the download is
	// asked for that commit and its path would be cached if it claimed success.
	temporary := string(posix.getenv("TMPDIR"))
	folder, resolved := package_real_path(temporary if temporary != "" else "/tmp")
	if !testing.expect(t, resolved) {return}
	template, joined := strings.concatenate({folder, "/noko-download.XXXXXX"})
	if !testing.expect(t, joined == nil) {return}
	pattern, converted := strings.clone_to_cstring(template)
	if !testing.expect(t, converted == nil) {return}
	if !testing.expect(t, posix.mkdtemp(([^]u8)(pattern)) != nil) {return}
	folder = string(pattern)
	defer os.remove_all(folder)
	lock_path, lock_joined := strings.concatenate({folder, "/noko-lock.json"})
	store_path, store_joined := strings.concatenate({folder, "/.noko/packages"})
	database_path, database_joined := strings.concatenate({folder, "/noko.db"})
	if !testing.expect(t, lock_joined == nil && store_joined == nil && database_joined == nil) {return}
	if !testing.expect(t, os.write_entire_file(lock_path, PINNED_LOCK) == nil) {return}

	services := pkglocal.Services{ctx = &host, validate = package_validate_service, verify_scope = package_verify_service, github = package_store_counted_github}
	// A cloned message and a formatted one, each with memory and without.
	messages := []connector_github.Result{{status = .Not_Found}, {status = .Http, http_status = 500}}
	for reply in messages {
		for starved in ([]bool{false, true}) {
			download_reply = reply
			download_trace = {starve = starved}
			done := pkglocal.run({verb = .Ci, scope = "project"}, {folder, "", database_path}, services)
			testing.expect_value(t, download_trace.calls, 1)
			testing.expect(t, download_trace.pinned)
			testing.expectf(t, (download_trace.refusals > 0) == starved, "%v: %d refusals", reply, download_trace.refusals)
			testing.expectf(t, done.code == 1 && !done.committed && !done.recovery && done.out == "", "%v: %d %q", reply, done.code, done.out)
			expected := "package: the GitHub download failed\n"
			if !starved {
				expected = "package: GitHub repository, branch or commit not found, or it is private\n" if reply.status == .Not_Found else "package: GitHub answered with HTTP 500\n"
			}
			testing.expect_value(t, done.err, expected)
			pkglocal.outcome_destroy(&done)
			unchanged, read := os.read_entire_file(lock_path, context.temp_allocator)
			testing.expect(t, read == nil && string(unchanged) == PINNED_LOCK)
			testing.expect(t, !os.exists(store_path) && !os.exists(database_path))
		}
	}

	// A published failure through the command's own callback keeps its stage.
	download_reply = {status = .File, published = true}
	published := services
	published.github_download = package_store_published_github
	download_trace = {}
	done := pkglocal.run({verb = .Ci, scope = "project"}, {folder, "", database_path}, published)
	defer pkglocal.outcome_destroy(&done)
	testing.expect_value(t, download_trace.calls, 1)
	testing.expectf(t, done.code == 1 && !done.committed && done.recovery && done.out == "", "%d %q", done.code, done.out)
	file := string(published_path[:published_length])
	stage := file[:max(strings.last_index_byte(file, '/'), 0)]
	testing.expect(t, stage != "" && strings.contains(done.err, stage))
	kept, read := os.read_entire_file(file, context.temp_allocator)
	testing.expect(t, read == nil && string(kept) == "rival")
	testing.expect(t, !os.exists(store_path) && !os.exists(database_path))
	os.remove_all(stage)
}

@(private = "file", thread_local)
published_path: [posix.PATH_MAX]u8

@(private = "file", thread_local)
published_length: int

// The command's callback, then another object under the name it left.
@(private = "file")
package_store_published_github :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> pkglocal.Download {
	download_trace.calls += 1
	published_length = copy(published_path[:], path)
	done := package_github_download_service(ctx, source, revision, path)
	_ = os.write_entire_file(path, "rival")
	return done
}

@(private = "file")
PINNED_REVISION :: "0123456789012345678901234567890123456789"

@(private = "file")
PINNED_LOCK :: `{"generatedBy":"noko","lockfileVersion":1,"packages":{"tool":{"dependencies":[],"integrity":{"algorithm":"sha256","digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"tool","plugins":[],"source":{"gitRevision":"` + PINNED_REVISION + `","kind":"GitHub","reference":"https://github.com/o/r.git"},"version":"1.0.0"}}}`

@(private = "file")
Download_Trace :: struct {
	starve:          bool, // the callback has no memory for its message
	pinned:          bool,
	calls, refusals: int,
}

@(private = "file", thread_local)
download_trace: Download_Trace

@(private = "file")
package_store_count_refusal :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	(^int)(data)^ += 1
	return nil, .Out_Of_Memory
}

// The callback of the command, recording what it was asked and refused.
@(private = "file")
package_store_counted_github :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string {
	download_trace.calls += 1
	download_trace.pinned = revision == PINNED_REVISION
	if download_trace.starve {
		// The allocator lasts to the end of this block, so the call is inside it.
		context.allocator = mem.Allocator{procedure = package_store_count_refusal, data = &download_trace.refusals}
		return package_github_service(ctx, source, revision, path)
	}
	return package_github_service(ctx, source, revision, path)
}

// The output routine of the command through a recording writer.
@(private = "file")
package_store_output_cases :: proc(t: ^testing.T) {
	Written :: struct {
		out, err: strings.Builder,
		refuse:   bool, // stdout cannot be written
	}
	record :: proc(data: rawptr, stream: pdfcli.Stream, text: string) -> bool {
		w := (^Written)(data)
		if stream == .Out {
			strings.write_string(&w.out, text)
			return !w.refuse
		}
		strings.write_string(&w.err, text)
		return true
	}
	rows := []pkglocal.Outcome {
		{code = 0, out = "installed a\n", committed = true},
		{code = 0, out = "installed a\n", err = "package: store committed; database not synced\n", committed = true, unsynced = true},
		{code = 1, err = pkglocal.LOST_RECOVERY, lost = true, recovery = true},
		// The report or the warning was lost after a commit.
		{code = 0, err = pkglocal.LOST_COMMITTED, committed = true, lost = true},
		{code = 0, err = pkglocal.LOST_UNSYNCED, committed = true, unsynced = true, lost = true},
		{code = 0, out = "installed a\n", err = pkglocal.LOST_UNSYNCED, committed = true, unsynced = true, lost = true},
	}
	for row in rows {
		for refuse in ([]bool{false, true}) {
			written := Written{out = strings.builder_make(context.temp_allocator), err = strings.builder_make(context.temp_allocator), refuse = refuse}
			code := package_store_emit(row, {data = &written, write = record})
			testing.expect_value(t, code, 1 if refuse else row.code)
			testing.expect_value(t, strings.to_string(written.out), row.out)
			testing.expect_value(t, strings.to_string(written.err), "package: writing the result failed\n" if refuse else row.err)
		}
	}
}

@(private = "file")
STARTER :: `{"id":"example","nodes":[]}` + "\n"

@(private = "file", thread_local)
edited_tree: string // the installed definition the next verification replaces

// The real verification, then another writer in the installed tree.
@(private = "file")
package_store_verify_then_edit :: proc(scope, cwd, home: string, allocator: runtime.Allocator) -> (pkgcli.Verified_Scope, string) {
	verified, err := pkgcli.verified_scope(scope, cwd, home, allocator)
	if err == "" && os.write_entire_file(edited_tree, `{"id":"example","nodes":[{"id":"later"}]}`) != nil {
		return {}, "fixture edit failed"
	}
	return verified, err
}

// A package of `package init`, installed and synced through the real services.
@(private = "file")
package_store_framed_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	temporary := string(posix.getenv("TMPDIR"))
	folder, resolved := package_real_path(temporary if temporary != "" else "/tmp")
	if !testing.expect(t, resolved) {return}
	pattern := strings.clone_to_cstring(strings.concatenate({folder, "/noko-framed.XXXXXX"}))
	if !testing.expect(t, posix.mkdtemp(([^]u8)(pattern)) != nil) {return}
	folder = string(pattern)
	defer os.remove_all(folder)
	source := strings.concatenate({folder, "/pkg"})
	project := strings.concatenate({folder, "/project"})
	if !testing.expect(t, os.make_directory(project, os.perm_number(0o700)) == nil) {return}
	started := pkgcli.run({"init", source}, folder, "")
	if !testing.expect_value(t, started.code, 0) {return}

	host := Package_Store_Host{cwd = project}
	services := pkglocal.Services {
		ctx          = &host,
		validate     = package_validate_service,
		snapshot     = package_snapshot_service,
		verify_scope = package_verify_service,
		verified     = package_verified_service,
	}
	environment := pkglocal.Env{project, "", strings.concatenate({folder, "/noko.db"})}
	// Install ends with the automatic sync.
	installed := pkglocal.run({verb = .Install, target = source, scope = "project"}, environment, services)
	if !testing.expectf(t, installed.code == 0 && installed.err == "", "install: %s", installed.err) {return}

	evidence, problem := package_verified_service(&host, "project")
	testing.expect_value(t, problem, "")
	testing.expect_value(t, evidence.lock_name, "noko-lock.json")
	if !testing.expect_value(t, len(evidence.packages), 1) || !testing.expect_value(t, len(evidence.packages[0].workflows), 1) {return}
	testing.expect_value(t, string(evidence.packages[0].workflows[0].bytes), STARTER)

	edited_tree = strings.concatenate({project, "/.noko/packages/", pkgview.installed_key(evidence.packages[0].name), "/workflow.json"})
	host.scope = package_store_verify_then_edit
	// The explicit sync keeps the verified bytes: nothing differs from the rows.
	synced := pkglocal.run({verb = .Sync, scope = "project"}, environment, services)
	testing.expectf(t, synced.code == 0 && strings.contains(synced.out, "updated=0 unchanged=1"), "%s%s", synced.out, synced.err)
	host.scope = nil
	drifted := pkglocal.run({verb = .Sync, scope = "project"}, environment, services)
	testing.expectf(t, drifted.code != 0 && strings.contains(drifted.err, "digest mismatch"), "%s", drifted.err)
}

@(private = "file")
package_store_fake_snapshot :: proc(path, cwd: string, allocator: runtime.Allocator) -> (pkgcli.Snapshot, string) {
	if path == "refused" {return {}, "denied"}
	@(static, rodata) DEFINITION := [2]u8{'{', '}'}
	@(static) workflows := [1]pkgcli.Snapshot_Workflow{{id = "w", path = ""}}
	workflows[0].bytes = DEFINITION[:]
	return {name = "n", version = "1", digest = "d", workflows = workflows[:]}, ""
}

// The snapshot reaches the store whole or not at all.
@(private = "file")
package_store_snapshot_cases :: proc(t: ^testing.T) {
	host := Package_Store_Host{snapshot = package_store_fake_snapshot}
	refused, denied := package_snapshot_service(&host, "refused")
	testing.expect(t, denied == "denied" && refused.name == "" && refused.workflows == nil)
	for k in 1 ..< 8 {
		state := Nth_Allocator{backing = context.allocator, refuse_at = k}
		v: pkglocal.Package_Snapshot
		problem: string
		{
			context.allocator = mem.Allocator{package_store_refuse_nth, &state}
			v, problem = package_snapshot_service(&host, "p")
		}
		if problem != "" {
			testing.expect(t, v.name == "" && v.digest == "" && v.workflows == nil)
			continue
		}
		testing.expect(t, v.validated == pkglocal.Validated{"n", "1", "d"})
		testing.expect(t, len(v.workflows) == 1 && v.workflows[0].id == "w" && string(v.workflows[0].bytes) == "{}")
		if state.calls < k {break}
	}
}

@(private = "file", thread_local)
settings_reads: int

@(private = "file")
unreadable_settings :: proc(m: ^Models_Config, home: string) {
	settings_reads += 1
	m.status = .IO
}

@(private = "file")
cursor_settings :: proc(m: ^Models_Config, home: string) {
	settings_reads += 1
	m.config.routes[.Cursor].user = "fake-cursor"
	m.status = .Ready
}

@(private = "file")
package_help_reads_no_settings :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Row :: struct {
		line:  string,
		reads: int,
	}
	rows := make([dynamic]Row)
	for prefix in ([]string{"package", "workflow package"}) {
		for verb in ([]string{"run", "temp-run"}) {
			head := strings.concatenate({"noko ", prefix, " ", verb, " name --authorize-launch --claude /fixture"})
			for help in ([]string{"--help", "-h"}) {
				append(&rows, Row{strings.concatenate({head, " ", help}), 0})
			}
			// Not a well formed help request: the command reads its settings.
			for rest in ([]string{" --bogus --help", " --help --input", " -- --help", ""}) {
				append(&rows, Row{strings.concatenate({head, rest}), 1})
			}
		}
	}
	for row in rows {
		args := strings.fields(row.line)
		settings_reads = 0
		out, exit := model_args_apply(args, unreadable_settings)
		testing.expectf(t, settings_reads == row.reads && exit == row.reads && slice.equal(out, args), "%s: %d reads, exit %d", row.line, settings_reads, exit)
	}
}

// A lost allocation fails the command with its own status and no route advice.
@(private = "file")
model_defaults_keep_memory_apart :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	args := strings.fields("noko ai run --authorize-launch --cursor /c")

	// The config is the first allocation and the argv the second.
	for refuse_at in 1 ..= 2 {
		state := Nth_Allocator{backing = context.allocator, refuse_at = refuse_at}
		settings_reads = 0
		out, exit := model_args_apply(args, cursor_settings, mem.Allocator{package_store_refuse_nth, &state})
		testing.expect(t, state.calls == refuse_at)
		testing.expectf(t, exit == 1 && slice.equal(out, args) && settings_reads == refuse_at - 1, "allocation %d: exit %d", refuse_at, exit)
	}
	settings_reads = 0
	out, exit := model_args_apply(args, cursor_settings)
	testing.expect(t, exit == 0 && settings_reads == 1)
	testing.expect(t, slice.equal(out, []string{"noko", "ai", "run", "--authorize-launch", "--cursor", "/c", "--model", "fake-cursor", "--grant-model", "fake-cursor"}))
	// A required route that is not configured, and a command that names its model.
	missing := strings.fields("noko workflow run --authorize-launch --codex /c f")
	_, missing_exit := model_args_apply(missing, cursor_settings)
	testing.expect_value(t, missing_exit, 2)
	settings_reads = 0
	named := strings.fields("noko ai run --authorize-launch --codex /c --model mine")
	kept, kept_exit := model_args_apply(named, unreadable_settings)
	testing.expect(t, kept_exit == 0 && settings_reads == 0 && slice.equal(kept, named))
}

@(test)
package_store_parsing_keeps_selectors_and_grants :: proc(t: ^testing.T) {
	testing.expect(t, pkglocal.service_reason("") != "")
	{
		context.allocator = context.temp_allocator
		testing.expect_value(t, pkglocal.service_reason("package: denied\n"), "denied")
	}
	{
		result := ""
		{
			context.allocator = mem.Allocator{procedure = package_store_refuse_alloc}
			result = pkglocal.service_reason("package: denied\n")
		}
		testing.expect(t, result != "")
	}
	package_store_service_cases(t)
	package_help_reads_no_settings(t)
	model_defaults_keep_memory_apart(t)
	install, usage := package_store_parse({"install", "--source", "dir", "--locked", "--registry-local-path", "r"}, context.temp_allocator)
	testing.expect_value(t, usage, "")
	testing.expect(t, install.options.target == "dir" && install.options.source == "" && install.options.locked)
	testing.expect_value(t, install.options.local_path, "r")
	for verb in ([]string{"install", "checkout", "update"}) {
		command, problem := package_store_parse({verb, "https://github.com/o/r/tree/main/pkg"}, context.temp_allocator)
		testing.expect(t, problem == "" && command.options.target == "https://github.com/o/r/tree/main/pkg")
	}
	ci, ci_usage := package_store_parse({"ci", "name", "--source", "dir"}, context.temp_allocator)
	testing.expect(t, ci_usage == "" && ci.options.target == "name" && ci.options.source == "dir")
	run, run_usage := package_store_parse({"run", "name", "--authorize-launch", "--claude", "/c", "--working-dir", "w"}, context.temp_allocator)
	testing.expect(t, run_usage == "" && run.working_dir == "w")
	testing.expect(t, slice.equal(run.options.grant, []string{"--authorize-launch", "--claude", "/c"}))
}
