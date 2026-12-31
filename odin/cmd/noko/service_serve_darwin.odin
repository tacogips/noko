#+build darwin
package main

// Darwin side of `noko service serve --once --root DIR --profile NAME`.
//
// Order: signals and the five second deadline, the private root and the compiled
// catalog, the stdin token, then the ephemeral IPv4 loopback listener. A bad root,
// source or profile therefore fails before anything binds. The root handle is closed
// as soon as the catalog is compiled. Exactly one connection is served. A refused
// request, a disconnect and an allocation failure all end in the same release of the
// listener, catalog and token. Nothing is launched and nothing is written.
//
// stdin carries exactly 64 lowercase hex characters and one LF, then EOF. stdout
// receives one line, http://127.0.0.1:PORT/graphql. The request sends the token as
// `Authorization: Bearer <secret>`, with the bound Host and either no Origin or the
// exact bound HTTP origin.

import "core:c"
import "core:mem"
import "core:net"
import "core:time"
import pdfcli "../../pdfcli"
import sapi "../../serviceapi"
import sm "../../servicemanifest"
import local "../../servicemanifest/local"
import "../../../vendor/odin-graphql/graphql/transport"

foreign import service_libc "system:c"

@(private = "file")
Service_Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign service_libc {
	@(private = "file", link_name = "__error")
	service_errno_loc :: proc() -> ^c.int ---
	@(private = "file", link_name = "alarm")
	service_alarm :: proc(seconds: c.uint) -> c.uint ---
	@(private = "file", link_name = "poll")
	service_poll :: proc(fds: ^Service_Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
}

// One channel. Keep it at one address, the Api holds pointers into itself.
Service_Serve :: struct {
	api:           sapi.Api,
	token:         [CATALOG_SERVE_TOKEN_BYTES]u8,
	authority:     [32]u8,
	authority_len: int,
}

// Absent Origin or exactly one that equals the bound HTTP origin. A repeat is refused.
service_origin_ok :: proc(headers: []transport.Header, authority: string) -> bool {
	PREFIX :: "http://"
	seen := 0
	for header in headers {
		if !catalog_serve_fold_equal(header.name, "origin") {continue}
		seen += 1
		value := header.value
		if len(value) != len(PREFIX) + len(authority) || value[:len(PREFIX)] != PREFIX || value[len(PREFIX):] != authority {
			return false
		}
	}
	return seen <= 1
}

// The one principal of this channel, only for a request with the launch bearer, the
// bound Host and an allowed Origin. The principal never comes from the request.
service_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Service_Serve)ctx
	if serve == nil || serve.authority_len == 0 {return nil, false}
	authority := string(serve.authority[:serve.authority_len])
	if !service_origin_ok(headers, authority) {return nil, false}
	if !serve_bearer_ok(headers, authority, &serve.token) {return nil, false}
	return sapi.principal(&serve.api), true
}

// Open the private root and compile the catalog. The root handle is closed before
// this returns. The result is empty on failure and the code is a fixed word.
service_serve_load :: proc(root_path: string, svc: ^sm.Service) -> (code: string) {
	root, rerr := local.open_root(root_path)
	if rerr != .None {return "root"}
	loaded, serr, detail := sm.open_service(local.fs(&root), .Darwin, SERVICE_RESERVED[:])
	local.close_root(&root)
	if serr == .Out_Of_Memory {return "internal"}
	if serr == .Compile {return "compile" if detail != .Out_Of_Memory else "internal"}
	if serr != .None {return "source"}
	svc^ = loaded
	return ""
}

// One bounded wait for a connection within the five second lifetime.
service_serve_wait :: proc(listener: net.TCP_Socket, start: time.Tick) -> Serve_Wait {
	if i64(time.tick_since(start)) >= SERVICE_SERVE_RUN_NS {return .Expired}
	pfd := Service_Pollfd{fd = c.int(listener), events = 1}
	ready := service_poll(&pfd, 1, CATALOG_SERVE_POLL_MS)
	if ready < 0 {return .Idle if service_errno_loc()^ == 4 else .Failed}
	if ready == 0 {return .Idle}
	return .Ready if pfd.revents & 1 != 0 else .Failed
}

service_serve_run :: proc(opts: Service_Serve_Options, start: time.Tick) -> int {
	if !catalog_serve_signals() {return service_refuse("signal")}
	_ = service_alarm(SERVICE_SERVE_BACKSTOP_SECONDS)

	svc: sm.Service
	storage: Service_Effects_Storage
	effects: sm.Effects
	defer sm.close_service(&svc)

	serve: Service_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if opts.effects {
		root, rerr := local.open_root(opts.root)
		if rerr != .None {return service_refuse("root")}
		local.close_root(&root)
		err: sm.Error
		effects, err = service_effects_build(&storage, .Darwin)
		if err != .None {return service_refuse("effect_catalog")}
		if !sapi.init_effects(&serve.api, &effects, opts.profile) {return service_refuse("profile")}
	} else {
		if code := service_serve_load(opts.root, &svc); code != "" {return service_refuse(code)}
		if !sapi.init(&serve.api, &svc.catalog, opts.profile) {return service_refuse("profile")}
	}
	if !catalog_serve_secret(&serve.token) {return service_refuse("secret")}

	listener, port, lerr := transport.listen(0)
	if lerr != nil {return service_refuse("bind")}
	defer transport.close_listener(listener)
	ep, eerr := net.bound_endpoint(listener)
	addr, is4 := ep.address.(net.IP4_Address)
	if eerr != nil || !is4 || addr != net.IP4_Loopback || ep.port != port || port < 1 || port > 65535 {
		return service_refuse("bind")
	}
	serve.authority_len = catalog_serve_authority(serve.authority[:], port)
	line: [64]u8
	n := 0
	for s in ([]string{"http://", string(serve.authority[:serve.authority_len]), "/graphql\n"}) {
		copy(line[n:], s)
		n += len(s)
	}
	if !pdfcli.write_all(.Out, string(line[:n])) {return service_refuse("announce")}

	for {
		switch service_serve_wait(listener, start) {
		case .Expired: return 124
		case .Failed: return service_refuse("accept")
		case .Idle: continue
		case .Ready:
		}
		status, serr := transport.serve_one_with_executor(
			listener, sapi.transport_execute, rawptr(&serve.api), service_serve_identify, rawptr(&serve), sapi.limits(), context.allocator,
		)
		if serr != .None && serr != .Io {return service_refuse("serve")}
		return 0 if serr == .None && status == 200 else 1
	}
}
