#+build darwin
package meshserve

// Darwin host of `mesh serve`. It gathers facts from meshstore, asks the pure
// admission decision and serves one bounded request per connection on an owned
// loopback socket. It dials nothing. Agents run only behind the injected
// launcher.

import "base:intrinsics"
import rules "../meshrules"
import store "../meshstore"
import "core:c"
import "core:fmt"
import "core:net"
import "core:sys/posix"
import "core:time"

LOCAL_BIND_ENV :: "NOKO_MESH_LOCAL_BIND"
MAX_REQUESTS_ENV :: "NOKO_MESH_SERVE_MAX_REQUESTS"

// Start one admitted task on the local drone. The strings are borrowed for the
// call. The adapter that supplies it keeps agent access behind Miko.
Drone_Launcher :: #type proc(ctx: rawptr, task: Sub_Task) -> bool

Options :: struct {
	has_local_bind:   bool,
	local_bind:       string,
	has_max_requests: bool,
	max_requests:     string,
	launcher:         Drone_Launcher, // nil in the offline command
	launcher_ctx:     rawptr,
}

@(private)
Server :: struct {
	root:         string,
	config:       ^store.Config,
	launcher:     Drone_Launcher,
	launcher_ctx: rawptr,
}

@(private)
Reply :: struct {
	status: int,
	body:   string,
}

@(private)
SLICE_MS :: 50
@(private)
REQUEST_LIMIT :: 5 * time.Second

@(private)
stop_flag: bool

@(private)
on_stop :: proc "c" (sig: posix.Signal) {
	intrinsics.atomic_store(&stop_flag, true)
}

@(private)
stopped :: proc() -> bool {
	return intrinsics.atomic_load(&stop_flag)
}

@(private)
write_fd :: proc(fd: i32, text: string) -> bool {
	data := transmute([]u8)text
	done, retries := 0, 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR && retries < 16 {
			retries += 1
			continue
		}
		if n <= 0 || int(n) > remaining {
			return false
		}
		done += int(n)
	}
	return true
}

@(private)
fail :: proc(err_fd: i32, text: string) -> int {
	_ = write_fd(err_fd, fmt.tprintf("noko: error: %s\n", text))
	return 1
}

@(private)
store_text :: proc(err: store.Error) -> string {
	switch err {
	case .None: return ""
	case .Invalid: return "NOKO_MESH_ROOT must name a private absolute directory"
	case .Unsafe: return "mesh store directory or files are not private"
	case .Unsupported, .Unsupported_Record: return "mesh store layout or version is unsupported"
	case .Busy: return "mesh store is busy"
	case .Corrupt: return "mesh store data is invalid"
	case .Out_Of_Memory: return "out of memory"
	case .IO: return "mesh store io failed"
	case .Indeterminate: return "the change may be committed, inspect the mesh state before another change"
	}
	return "mesh store io failed"
}

// The enrolled main peer that queued records are addressed to, if any.
@(private)
main_peer :: proc(list: ^store.Peer_List) -> string {
	for peer in list.rows {
		if peer.role == .Main {
			return peer.env_id
		}
	}
	return ""
}

@(private)
error_reply :: proc(status: int, text: string) -> Reply {
	return {status, fmt.tprintf("{{\"error\":\"%s\"}}", text)}
}

@(private)
store_reply :: proc(err: store.Error) -> Reply {
	return error_reply(err == .Busy ? 503 : 500, store_text(err))
}

// Route one complete request. Replies borrow the temp allocator.
@(private)
respond :: proc(s: ^Server, method, path: string, body: []u8) -> Reply {
	config := s.config
	switch {
	case method == "GET" && path == "/health":
		return {200, fmt.tprintf("{{\"env_id\":\"%s\",\"role\":\"%s\",\"listen\":\"%s\",\"tailscale_federation\":\"unavailable\"}}", config.env_id, rules.role_name(config.role), config.listen)}
	case method == "GET" && path == "/status":
		peers, perr := store.read_peers(s.root)
		if perr != .None {
			return store_reply(perr)
		}
		defer store.peers_destroy(&peers)
		tasks, queued, err := queue_counts(s.root)
		if err != .None {
			return store_reply(err)
		}
		return {200, fmt.tprintf("{{\"env_id\":\"%s\",\"role\":\"%s\",\"peer_count\":%d,\"sub_task_count\":%d,\"outbox_count\":%d}}", config.env_id, rules.role_name(config.role), len(peers.rows), tasks, queued)}
	case method == "POST" && path == "/sub/task":
		task, ok := parse_sub_task(body)
		if !ok {
			return error_reply(400, "invalid sub task")
		}
		peers, perr := store.read_peers(s.root)
		if perr != .None {
			return store_reply(perr)
		}
		defer store.peers_destroy(&peers)
		created, err := admit_task(s.root, task, main_peer(&peers), time.to_unix_seconds(time.now()))
		if err != .None {
			return store_reply(err)
		}
		if !created {
			return error_reply(409, "sub task already exists")
		}
		return {201, fmt.tprintf("{{\"task_id\":\"%s\",\"status\":\"pending\"}}", task.task_id)}
	case method == "POST" && path == "/sub/launch":
		if s.launcher == nil {
			return error_reply(503, "local drone launcher unavailable")
		}
		task, ok := parse_sub_task(body)
		if !ok {
			return error_reply(400, "invalid sub task")
		}
		if !s.launcher(s.launcher_ctx, task) {
			return error_reply(502, "local drone launch failed")
		}
		return {200, fmt.tprintf("{{\"task_id\":\"%s\",\"status\":\"launched\"}}", task.task_id)}
	case method == "POST" && path == "/federation/dial":
		return error_reply(503, FEDERATION_UNAVAILABLE)
	}
	return error_reply(404, "unknown route")
}

@(private)
reason_phrase :: proc(status: int) -> string {
	switch status {
	case 200: return "OK"
	case 201: return "Created"
	case 400: return "Bad Request"
	case 404: return "Not Found"
	case 409: return "Conflict"
	case 413: return "Payload Too Large"
	case 502: return "Bad Gateway"
	case 503: return "Service Unavailable"
	}
	return "Internal Server Error"
}

// Wait for readiness until the request deadline or a stop signal.
@(private)
ready :: proc(sock: net.TCP_Socket, events: posix.Poll_Event, start: time.Tick) -> bool {
	for !stopped() && time.tick_since(start) < REQUEST_LIMIT {
		fds := [1]posix.pollfd{{fd = posix.FD(c.int(sock)), events = events}}
		n := posix.poll(raw_data(fds[:]), 1, SLICE_MS)
		if n > 0 {
			return true
		}
		if n < 0 && posix.errno() != .EINTR {
			return false
		}
	}
	return false
}

@(private)
send_reply :: proc(client: net.TCP_Socket, reply: Reply, start: time.Tick) {
	wire := fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", reply.status, reason_phrase(reply.status), len(reply.body), reply.body)
	data := transmute([]u8)wire
	sent := 0
	for sent < len(data) {
		if !ready(client, {.OUT}, start) {
			return
		}
		n, err := net.send_tcp(client, data[sent:])
		if err != nil || n <= 0 {
			return
		}
		sent += n
	}
	_ = net.shutdown(client, .Send)
}

// Read one request within the size and time bounds, then answer it. A peer that
// closes early or stalls gets a bad request answer.
@(private)
serve_one :: proc(s: ^Server, client: net.TCP_Socket, buf: []u8) {
	start := time.tick_now()
	used := 0
	for {
		head, state := parse_head(buf[:used])
		switch state {
		case .Bad:
			send_reply(client, error_reply(400, "malformed request"), start)
			return
		case .Too_Large:
			send_reply(client, error_reply(413, "request too large"), start)
			return
		case .Ready:
			total := head.head_len + head.content_length
			if used >= total {
				send_reply(client, respond(s, head.method, head.path, buf[head.head_len:total]), start)
				return
			}
		case .Incomplete:
		}
		if used >= len(buf) {
			send_reply(client, error_reply(413, "request too large"), start)
			return
		}
		if !ready(client, {.IN}, start) {
			break
		}
		n, err := net.recv_tcp(client, buf[used:])
		if err != nil || n <= 0 {
			break
		}
		used += n
	}
	send_reply(client, error_reply(400, "incomplete request"), start)
}

@(private)
serve_loop :: proc(s: ^Server, address: rules.Address, limit: int, out_fd, err_fd: i32) -> int {
	intrinsics.atomic_store(&stop_flag, false)
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	posix.signal(.SIGINT, on_stop)
	posix.signal(.SIGTERM, on_stop)

	endpoint := net.Endpoint{address = net.IP4_Loopback, port = int(address.port)}
	host := "127.0.0.1"
	if address.v6 {
		endpoint.address = net.IP6_Loopback
		host = "[::1]"
	}
	listener, lerr := net.listen_tcp(endpoint, 16)
	if lerr != nil {
		return fail(err_fd, "cannot bind the local address")
	}
	defer net.close(listener)
	bound, berr := net.bound_endpoint(listener)
	if berr != nil || bound.port < 1 || net.set_blocking(listener, false) != nil {
		return fail(err_fd, "cannot bind the local address")
	}
	if !write_fd(out_fd, fmt.tprintf("listening %s:%d\n", host, bound.port)) {
		return fail(err_fd, "writing the result failed")
	}
	buf, merr := make([]u8, MAX_REQUEST)
	if merr != nil {
		return fail(err_fd, "out of memory")
	}
	defer delete(buf)
	served := 0
	for !stopped() && (limit == 0 || served < limit) {
		fds := [1]posix.pollfd{{fd = posix.FD(c.int(listener)), events = {.IN}}}
		n := posix.poll(raw_data(fds[:]), 1, SLICE_MS)
		if n < 0 && posix.errno() != .EINTR {
			return fail(err_fd, "accepting a local connection failed")
		}
		if n <= 0 {
			continue
		}
		client, _, aerr := net.accept_tcp(listener)
		if aerr != nil {
			continue
		}
		if net.set_blocking(client, false) == nil {
			serve_one(s, client, buf)
		}
		net.close(client)
		served += 1
		free_all(context.temp_allocator)
	}
	return 0
}

// Admit and serve the configured sub node. Zero after a clean stop, one after a
// refusal or failure. A refusal writes nothing to the store.
serve_cli :: proc(root: string, out_fd, err_fd: i32, options: Options) -> int {
	config, found, cerr := store.read_config(root)
	if cerr != .None {
		return fail(err_fd, store_text(cerr))
	}
	defer store.config_destroy(&config)

	facts := Serve_Facts {
		configured     = found,
		role           = config.role,
		has_listen     = config.has_listen,
		socket_valid   = rules.socket_valid(config.socket),
		has_local_bind = options.has_local_bind,
		// No live Tailscale peer resolution exists in this build.
		tailscale_live = false,
	}
	if config.has_listen {
		listen, ok := rules.parse_socket_addr(config.listen)
		facts.listen_valid_tailnet = ok && rules.is_tailnet(listen)
	}
	address: rules.Address
	if options.has_local_bind {
		address, facts.local_bind_loopback = loopback_bind(options.local_bind)
	}
	if refusal := admit_serve(facts); refusal != .None {
		return fail(err_fd, refusal_text(refusal))
	}
	limit := 0
	if options.has_max_requests {
		n, ok := parse_request_bound(options.max_requests)
		if !ok {
			return fail(err_fd, "NOKO_MESH_SERVE_MAX_REQUESTS must be a positive integer")
		}
		limit = n
	}
	if !rules.env_valid(config.env_id) {
		return fail(err_fd, store_text(.Corrupt))
	}
	if err := prepare_sub_tasks(root); err != .None {
		return fail(err_fd, store_text(err))
	}
	server := Server{root, &config, options.launcher, options.launcher_ctx}
	return serve_loop(&server, address, limit, out_fd, err_fd)
}
