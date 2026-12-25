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
import pkgcli "../../pkgcli"
import pkglocal "../../pkgstore/local"
import pkgview "../../pkgview"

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
