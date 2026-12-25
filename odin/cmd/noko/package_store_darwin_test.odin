#+test
package main

import "base:runtime"
import "core:mem"
import vmem "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"
import pkgcli "../../pkgcli"
import pkglocal "../../pkgstore/local"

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
