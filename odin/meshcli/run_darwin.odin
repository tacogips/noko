#+build darwin
package meshcli

// Host of the local mesh commands. Writes are silent. Exit 0 on success, 2 for
// invalid syntax or values and 1 for any operational failure.

import approot "../approot"
import rules "../meshrules"
import serve "../meshserve"
import store "../meshstore"
import "core:c"
import "core:sys/posix"
import "core:time"

ROOT_ENV :: "NOKO_MESH_ROOT"

Streams :: struct {
	out_fd: i32,
	err_fd: i32,
}

ROOT_ERROR :: "noko: error: NOKO_MESH_ROOT must name a private absolute directory\n"
WRITE_ERROR :: "noko: error: writing the result failed\n"
MEMORY_ERROR :: "noko: error: out of memory\n"
HOME_ERROR :: "noko: error: mesh needs NOKO_MESH_ROOT or a HOME directory\n"

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	retries := 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 {
			if posix.errno() == .EINTR && retries < 16 {
				retries += 1
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		done += int(n)
	}
	return true
}

@(private)
say :: proc(fd: i32, text: string) -> bool {
	return write_all(fd, transmute([]u8)text)
}

@(private)
store_message :: proc(err: store.Error) -> string {
	switch err {
	case .None:
		return ""
	case .Invalid:
		return ROOT_ERROR
	case .Unsafe:
		return "noko: error: mesh store directory or files are not private\n"
	case .Unsupported:
		return "noko: error: mesh store layout or version is unsupported\n"
	case .Unsupported_Record:
		return "noko: error: telemetry holds quota or task records this build cannot read\n"
	case .Busy:
		return "noko: error: mesh store is busy\n"
	case .Corrupt:
		return "noko: error: mesh store data is invalid\n"
	case .Out_Of_Memory:
		return MEMORY_ERROR
	case .IO:
		return "noko: error: mesh store io failed\n"
	case .Indeterminate:
		return "noko: error: the change may be committed, inspect the mesh state before another change\n"
	}
	return "noko: error: mesh store io failed\n"
}

@(private)
refusal_message :: proc(refusal: rules.Refusal) -> string {
	switch refusal {
	case .None:
		return ""
	case .Role_Change:
		return "noko: error: changing mesh role requires --reset\n"
	case .Env_Change:
		return "noko: error: changing mesh env-id requires --reset\n"
	case .Not_Initialized:
		return "noko: error: mesh is not initialized\n"
	case .Same_Env:
		return "noko: error: peer environment must differ from the local environment\n"
	case .Same_Role:
		return "noko: error: peer role must be opposite the local role\n"
	case .Addr_Required:
		return "noko: error: a main node requires the sub address\n"
	case .Env_Conflict:
		return "noko: error: peer environment is enrolled with another identity\n"
	case .Peer_Id_Conflict:
		return "noko: error: peer id is already enrolled\n"
	case .Binding_Conflict:
		return "noko: error: peer binding conflicts\n"
	case .Not_Enrolled:
		return "noko: error: node is not an enrolled peer\n"
	case .Active_Work:
		return "noko: error: sub tasks are still running; serve until they end before --reset\n"
	}
	return "noko: error: mesh request refused\n"
}

@(private)
failed :: proc(s: Streams, text: string) -> int {
	_ = say(s.err_fd, text)
	return 1
}

@(private)
finish_write :: proc(s: Streams, refusal: rules.Refusal, err: store.Error) -> int {
	if err != .None {
		return failed(s, store_message(err))
	}
	if refusal != .None {
		return failed(s, refusal_message(refusal))
	}
	return 0
}

@(private)
wall_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private)
emit :: proc(s: Streams, out: ^Out) -> int {
	if out.failed {
		return failed(s, MEMORY_ERROR)
	}
	if !write_all(s.out_fd, out.buf[:]) {
		return failed(s, WRITE_ERROR)
	}
	return 0
}

@(private)
execute :: proc(req: ^Request, s: Streams, root: string, options: serve.Options) -> int {
	out: Out
	defer delete(out.buf)
	switch req.action {
	case .Serve:
		return serve.serve_cli(root, s.out_fd, s.err_fd, options)
	case .Init:
		config := store.Config_Input {
			env_id     = req.values[.Env_Id],
			role       = req.role,
			has_listen = .Listen in req.given,
			listen     = req.values[.Listen],
			socket     = req.values[.Tailscale_Socket],
		}
		refusal, err := store.initialize(root, config, req.reset)
		return finish_write(s, refusal, err)
	case .Peer_Add:
		refusal, err := store.peer_add(root, req.target, req.values[.Peer_Id], req.role, .Addr in req.given, req.values[.Addr])
		return finish_write(s, refusal, err)
	case .Peer_Remove:
		return finish_write(s, .None, store.peer_remove(root, req.target))
	case .Policy_Set:
		refusal, err := store.policy_set(root, req.target, req.tags[:req.n_tags])
		return finish_write(s, refusal, err)
	case .Policy_Show:
		policy, _, err := store.read_policy(root, req.target)
		if err != .None {
			return failed(s, store_message(err))
		}
		defer store.policy_destroy(&policy)
		for tag, i in policy.tags {
			if i > 0 {
				put(&out, ",")
			}
			put(&out, tag)
		}
		put(&out, "\n")
	case .Peer_List, .Nodes:
		list, err := store.read_peers(root)
		if err != .None {
			return failed(s, store_message(err))
		}
		defer store.peers_destroy(&list)
		key := req.action == .Nodes ? "nodes" : "peers"
		render_peers(&out, list.rows[:], wall_ms(), req.json, key)
	case .Telemetry:
		list, err := store.read_telemetry(root, req.has_target, req.target)
		if err != .None {
			return failed(s, store_message(err))
		}
		defer store.telemetry_destroy(&list)
		render_telemetry(&out, list.rows[:], req.json)
	}
	return emit(s, &out)
}

// Parse one request and report a usage problem.
@(private)
admit_request :: proc(args: []string, s: Streams) -> (req: Request, ok: bool) {
	problem: string
	req, problem = parse(args)
	if problem == "" {
		return req, true
	}
	_ = say(s.err_fd, "noko: error: ")
	_ = say(s.err_fd, problem)
	_ = say(s.err_fd, "\n")
	if problem == BAD_SHAPE || problem == "missing mesh action" {
		_ = say(s.err_fd, USAGE)
	}
	return req, false
}

// The answers of an existing root without a mesh store, for a default root
// that does not exist yet. Nothing is created.
@(private)
execute_absent :: proc(req: ^Request, s: Streams) -> int {
	out: Out
	defer delete(out.buf)
	switch req.action {
	case .Init:
		// Init asks for creation, so its root is never absent.
		return failed(s, store_message(.IO))
	case .Serve:
		_ = say(s.err_fd, "noko: error: ")
		_ = say(s.err_fd, serve.refusal_text(.Not_Configured))
		_ = say(s.err_fd, "\n")
		return 1
	case .Peer_Add:
		return failed(s, refusal_message(.Not_Initialized))
	case .Policy_Set:
		return failed(s, refusal_message(.Not_Enrolled))
	case .Peer_Remove:
		return 0
	case .Policy_Show:
		put(&out, "\n")
	case .Peer_List, .Nodes:
		key := req.action == .Nodes ? "nodes" : "peers"
		render_peers(&out, nil, wall_ms(), req.json, key)
	case .Telemetry:
		render_telemetry(&out, nil, req.json)
	}
	return emit(s, &out)
}

// Run one request against HOME/.noko/nokoapp. Only init creates it.
run_default :: proc(args: []string, s: Streams, home: string, options: serve.Options = {}) -> int {
	req, ok := admit_request(args, s)
	if !ok {
		return 2
	}
	switch approot.admit(home, .App, req.action == .Init) {
	case .Ready:
	case .Absent:
		return execute_absent(&req, s)
	case .No_Home:
		return failed(s, HOME_ERROR)
	case .Unsafe:
		return failed(s, store_message(.Unsafe))
	case .IO:
		return failed(s, store_message(.IO))
	}
	buf: [approot.MAX_PATH]u8
	root, located := approot.locate(home, .App, buf[:])
	if !located {
		return failed(s, store_message(.Unsafe))
	}
	return execute(&req, s, root, options)
}

// Run one request. An empty root is a refusal after the request is admitted.
run :: proc(args: []string, s: Streams, root: string, options: serve.Options = {}) -> int {
	req, ok := admit_request(args, s)
	if !ok {
		return 2
	}
	if root == "" {
		return failed(s, ROOT_ERROR)
	}
	return execute(&req, s, root, options)
}

process_main :: proc(args: []string) -> int {
	root := posix.getenv(ROOT_ENV)
	options: serve.Options
	if bind := posix.getenv(serve.LOCAL_BIND_ENV); bind != nil {
		options.has_local_bind, options.local_bind = true, string(bind)
	}
	if bound := posix.getenv(serve.MAX_REQUESTS_ENV); bound != nil {
		options.has_max_requests, options.max_requests = true, string(bound)
	}
	// A set variable is explicit even when empty. Only an unset one defaults.
	home := posix.getenv("HOME")
	home_text := home == nil ? "" : string(home)
	s := Streams{out_fd = 1, err_fd = 2}
	switch approot.choose(root != nil, home_text) {
	case .Explicit:
		return run(args, s, string(root), options)
	case .Default, .No_Home:
	}
	return run_default(args, s, home_text, options)
}
