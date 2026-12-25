#+build darwin
package main

// `noko mesh serve` with an agent (docs/migration/noko-research-mesh.md,
// section 6). The model default, the current folder, the token and the
// messages live here; odin/meshagent runs the drones.

import delegate "../../delegate"
import delegateagent "../../delegate/agent"
import mc "../../modelconfig"
import meshagent "../../meshagent"
import meshcli "../../meshcli"
import meshserve "../../meshserve"
import pdfcli "../../pdfcli"
import "core:strings"
import "core:sys/posix"

@(private = "file")
mesh_line :: proc(parts: ..string) {
	for p in parts {_ = pdfcli.write_all(.Err, p)}
	_ = pdfcli.write_all(.Err, "\n")
}

@(private = "file")
mesh_route :: proc(agent: delegate.Agent) -> (mc.Route, bool) {
	for r in mc.Route {
		if mc.route_name(r) == delegate.agent_name(agent) {return r, true}
	}
	return {}, false
}

// The canonical current folder, in temporary storage.
@(private = "file")
mesh_current_dir :: proc() -> (string, bool) {
	buf, resolved: [posix.PATH_MAX]u8
	cwd := posix.getcwd(raw_data(buf[:]), len(buf))
	if cwd == nil {return "", false}
	real := posix.realpath(cwd, raw_data(resolved[:]))
	if real == nil {return "", false}
	out, err := strings.clone(string(real), context.temp_allocator)
	return out, err == nil
}

// args is argv after "mesh serve".
mesh_agent_main :: proc(args: []string) -> int {
	req, problem := meshagent.parse(args)
	if problem != "" {
		mesh_line("noko: error: ", problem)
		_ = pdfcli.write_all(.Err, meshcli.USAGE)
		return 2
	}
	route, routed := mesh_route(req.launch.agent)
	if !routed {
		mesh_line("noko: error: this agent runs no tools and cannot take a task")
		return 2
	}
	if req.launch.model != "" {
		if !mc.model_ok(route, req.launch.model) {
			model_refused(route)
			return 2
		}
	} else {
		configured, code := configured_model(route, context.allocator)
		if code != 0 {return code}
		req.launch.model = configured
	}
	// Borrowed from the environment, which nothing here changes.
	held := posix.getenv(meshserve.TOKEN_ENV)
	token := held == nil ? "" : string(held)
	if !meshserve.token_valid(token) {
		mesh_line("noko: error: ", meshserve.TOKEN_REFUSAL)
		return 1
	}
	if req.launch.working_dir == "" && !delegateagent.needs_empty_folder(req.launch.agent) {
		cwd, ok := mesh_current_dir()
		if !ok {
			mesh_line("noko: error: the current directory cannot be read")
			return 1
		}
		req.launch.working_dir = cwd
	}
	switch delegateagent.check(req.launch.agent, req.launch.access.level, req.launch.executable, req.launch.working_dir, req.launch.home) {
	case .Ok:
	case .Access_Unsupported:
		mesh_line("noko: error: this agent does not support the access level")
		return 1
	case .Executable:
		mesh_line("noko: error: the executable is not usable for this agent (absolute canonical path required)")
		return 1
	case .Working_Dir:
		mesh_line("noko: error: the working directory is not usable for this agent")
		return 1
	case .Home:
		mesh_line("noko: error: the --home folder is not usable for this agent")
		return 1
	}
	state := meshagent.create(req, context.allocator)
	if state == nil {
		mesh_line("noko: error: out of memory")
		return 1
	}
	defer meshagent.destroy(state)
	return meshcli.process_agent_serve(meshagent.agent_host(state), token)
}
