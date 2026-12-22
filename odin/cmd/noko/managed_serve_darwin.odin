#+build darwin
package main

// Managed mode of `noko workflow serve`
// (docs/migration/noko-service-key-lifetime.md):
//
//   noko workflow serve --managed catalog --keys DIR --instance I --generation G --scope S ...
//   noko workflow serve --managed runtime N --store ROOT --keys DIR --instance I --generation G --scope session.status
//
// Selected only by a leading --managed. There is no stdin bearer. Each request
// is identified again from the key store, and the same grant is checked once
// more in a transaction right before the domain root or the run store opens.
// The one-shot bearer modes are unchanged.

import "core:mem"
import "core:net"
import "core:strings"
import "core:time"
import catalog "../../catalog"
import flowapi "../../flowapi"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runtimesession"
import sk "../../servicekeys"
import keylocal "../../servicekeys/local"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

MANAGED_CATALOG_USAGE :: "usage: noko workflow serve --managed catalog --keys DIR --instance I --generation G --scope S ...\n"
MANAGED_RUNTIME_USAGE :: "usage: noko workflow serve --managed runtime N --store ROOT --keys DIR --instance I --generation G --scope session.status\n"
MANAGED_USAGE :: MANAGED_CATALOG_USAGE + MANAGED_RUNTIME_USAGE

MANAGED_HELP :: MANAGED_USAGE + `Serve GraphQL on 127.0.0.1 for grants issued by "noko service key issue".
Run "noko workflow serve --managed catalog --help" or
"noko workflow serve --managed runtime --help". Only macOS is supported.
`

MANAGED_CATALOG_HELP :: MANAGED_CATALOG_USAGE + `Serve the explicit local catalog to managed grants. DIR is the key directory of
instance I. G must be greater than every generation this directory has mounted.
The --scope set is the ceiling of this mount. A request gets the intersection
of its grant and that ceiling. No dependency permission can be asserted.
NOKO_CATALOG_CONFIG and NOKO_CATALOG_STORE (or the matching _FD variables)
select the private project. Requests send "Authorization: Bearer <token>" and
"X-Noko-Generation: G" to the printed endpoint. Expiry and revocation are
checked on every request. At most 64 requests are served within 60 seconds.
Example: noko workflow serve --managed catalog --keys /private/keys --instance 000102030405060708090a0b0c0d0e0f --generation 1 --scope catalog.read
`

MANAGED_RUNTIME_HELP :: MANAGED_RUNTIME_USAGE + `Serve sessionStatus of the saved run N in the private store ROOT to managed
grants with session.status. G must be greater than every generation DIR has
mounted. Requests send "Authorization: Bearer <token>" and
"X-Noko-Generation: G" to the printed endpoint. Nothing launches, resumes or
writes a run. At most 64 requests are served within 60 seconds.
Example: noko workflow serve --managed runtime 1 --store /private/runs --keys /private/keys --instance 000102030405060708090a0b0c0d0e0f --generation 2 --scope session.status
`

// All strings borrow argv.
Managed_Options :: struct {
	host:       sk.Host,
	keys:       string,
	root:       string,
	run_id:     u64,
	instance:   [keylocal.ID_BYTES]u8,
	generation: u64,
	ceiling:    sk.Scopes,
}

// The exact ordered tails. tail starts at --managed.
managed_serve_parse :: proc(tail: []string) -> (opts: Managed_Options, ok: bool) {
	if len(tail) < 2 || tail[0] != "--managed" {return {}, false}
	at := 0
	switch tail[1] {
	case "catalog":
		opts.host = .Catalog
		at = 2
	case "runtime":
		opts.host = .Runtime
		if len(tail) < 5 || tail[3] != "--store" {return {}, false}
		opts.run_id = runhost.canonical_run_id(tail[2]) or_return
		if opts.run_id == 0 || !runhost.root_spelling_ok(tail[4]) {return {}, false}
		opts.root = tail[4]
		at = 5
	case:
		return {}, false
	}
	if len(tail) < at + 8 || tail[at] != "--keys" || tail[at + 2] != "--instance" || tail[at + 4] != "--generation" {return {}, false}
	opts.keys = tail[at + 1]
	if !keylocal.path_ok(opts.keys) {return {}, false}
	opts.instance = managed_parse_id(tail[at + 3]) or_return
	opts.generation = managed_parse_decimal(tail[at + 5]) or_return
	scopes, next := managed_parse_scopes(tail, at + 6) or_return
	family, _ := sk.scopes_host(scopes)
	if next != len(tail) || family != opts.host {return {}, false}
	opts.ceiling = scopes
	return opts, true
}

// The token of a request whose transport headers are exactly acceptable: no
// repeated name, the bound Host, the mounted generation, an absent or same
// Origin and one canonical Bearer. The result borrows the header value.
managed_request_token :: proc(headers: []transport.Header, authority, generation: string) -> (string, bool) {
	if authority == "" || generation == "" {return "", false}
	host, bearer, mounted, origin: string
	hosts, bearers, mounts, origins := 0, 0, 0, 0
	for header, i in headers {
		for other in headers[:i] {
			if strings.equal_fold(other.name, header.name) {return "", false}
		}
		value := strings.trim(header.value, " \t")
		switch {
		case strings.equal_fold(header.name, "host"):
			host = value
			hosts += 1
		case strings.equal_fold(header.name, "authorization"):
			bearer = value
			bearers += 1
		case strings.equal_fold(header.name, "x-noko-generation"):
			mounted = value
			mounts += 1
		case strings.equal_fold(header.name, "origin"):
			origin = value
			origins += 1
		}
	}
	if hosts != 1 || bearers != 1 || mounts != 1 || host != authority || mounted != generation {return "", false}
	if origins == 1 && (!strings.has_prefix(origin, "http://") || origin[len("http://"):] != authority) {return "", false}
	if len(bearer) != len("Bearer ") + keylocal.TOKEN_BYTES || !strings.has_prefix(bearer, "Bearer ") {return "", false}
	return bearer[len("Bearer "):], true
}

// The domain roots, injected so tests can count every open.
Managed_Root_Open :: #type proc() -> (catalog.Verified_Root, bool)
Managed_Root_Close :: #type proc(root: catalog.Verified_Root)

// Keep this storage at a stable address for the whole run.
Managed_Serve :: struct {
	store:           keylocal.Store,
	options:         keylocal.Options,
	authority:       [32]u8,
	authority_len:   int,
	generation_text: [20]u8,
	generation_len:  int,
	caller:          keylocal.Caller, // of the current request only
	live:            bool, // one identification allows one execution
	fault:           bool, // the key store failed, stop serving
	denied:          bool, // the final gate refused the current request
	principal:       u8, // its address is the catalog principal
	root_open:       Managed_Root_Open,
	root_close:      Managed_Root_Close,
	runtime:         Runtime_Server,
	read:            Runtime_Read_Proc,
	read_ctx:        rawptr,
}

// Claim the generation and prepare the request state. Nothing of the domain is
// opened here.
managed_serve_init :: proc(serve: ^Managed_Serve, opts: Managed_Options, options := keylocal.Options{}) -> keylocal.Error {
	serve^ = {}
	serve.options = options
	serve.root_open = catalog_read_root
	serve.root_close = catalog_close_root
	serve.read = runtime_read_confirmed
	digits := serve.generation_text[:]
	i := len(digits)
	for v := opts.generation; v > 0; v /= 10 {
		i -= 1
		digits[i] = u8('0' + v % 10)
	}
	serve.generation_len = copy(digits, digits[i:])
	return keylocal.mount(&serve.store, opts.keys, opts.instance, opts.generation, opts.host, opts.ceiling, options)
}

// Identify this request from the durable store. No earlier decision is reused.
managed_identify :: proc(serve: ^Managed_Serve, headers: []transport.Header) -> bool {
	serve.live, serve.denied = false, false
	serve.caller = {}
	if serve.fault {return false}
	token, shaped := managed_request_token(
		headers,
		string(serve.authority[:serve.authority_len]),
		string(serve.generation_text[:serve.generation_len]),
	)
	if !shaped {return false}
	caller, found, err := keylocal.identify(&serve.store, token, serve.options)
	if err != .None {
		serve.fault = true
		return false
	}
	if !found {return false}
	serve.caller, serve.live = caller, true
	return true
}

// The final gate before a resolver or a domain open.
@(private = "file")
managed_dispatch :: proc(serve: ^Managed_Serve, required: sk.Scopes) -> bool {
	decision, err := keylocal.dispatch(&serve.store, serve.caller.id, required, serve.options)
	if err != .None {serve.fault = true}
	if err != .None || decision != .Admit {
		serve.denied = true
		return false
	}
	return true
}

managed_catalog_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Managed_Serve)ctx
	if serve == nil || !managed_identify(serve, headers) {return nil, false}
	return rawptr(&serve.principal), true
}

// The scopes a catalog field needs, from its own descriptor.
managed_required_scopes :: proc(grants: flowapi.Catalog_Grants) -> (required: sk.Scopes) {
	if .Read in grants {required += {.Catalog_Read}}
	if .Source in grants {required += {.Catalog_Read, .Catalog_Source}}
	if .Author in grants {required += {.Catalog_Author}}
	if .Delete in grants {required += {.Catalog_Delete}}
	return
}

@(private = "file")
Managed_Call :: struct {
	serve:  ^Managed_Serve,
	caller: catalog.Caller,
	grants: flowapi.Catalog_Grants,
}

// Runs only for the one root that catalog admission selected. The grant is
// checked again, then the domain root opens for the typed executor.
@(private = "file")
managed_catalog_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	call := cast(^Managed_Call)host
	if call == nil || principal != rawptr(&call.caller) {return {}, .Failed}
	required: sk.Scopes
	for descriptor in flowapi.CATALOG_FIELDS {
		if descriptor.name != field {continue}
		if (descriptor.kind == .Query && kind == .Query) || (descriptor.kind == .Mutation && kind == .Mutation) {
			required = managed_required_scopes(descriptor.grants)
		}
	}
	if required == {} || !managed_dispatch(call.serve, required) {return {}, .Failed}
	root, valid := call.serve.root_open()
	if !valid {return {}, .Failed}
	defer call.serve.root_close(root)
	server := Catalog_Server{root = &root, caller = &call.caller, grants = call.grants}
	return catalog_server_resolve(rawptr(&server), principal, kind, field, args, arena)
}

managed_catalog_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	serve := cast(^Managed_Serve)ctx
	if serve == nil || !serve.live || principal == nil || principal != rawptr(&serve.principal) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	serve.live = false
	scopes := serve.caller.scopes
	call := Managed_Call {
		serve = serve,
		caller = catalog.Caller {
			principal = "local",
			read = .Catalog_Read in scopes,
			source = .Catalog_Source in scopes,
			author = .Catalog_Author in scopes,
			delete = .Catalog_Delete in scopes,
		},
	}
	if call.caller.read {call.grants += {.Read}}
	if call.caller.read && call.caller.source {call.grants += {.Source}}
	if call.caller.author {call.grants += {.Author}}
	if call.caller.delete {call.grants += {.Delete}}
	bounds := flowapi.Catalog_Projection_Bounds{known = true, bytes = CATALOG_SERVER_RECEIPT_BYTES}
	response, ok := flowapi.catalog_execute(rawptr(&call.caller), call.grants, body, bounds, limits, rawptr(&call), managed_catalog_resolve, allocator)
	if ok && serve.denied {gql.destroy_response(&response, allocator)}
	if !ok || serve.denied {return gql.error_response(.Forbidden, allocator = allocator), .None}
	return response, .None
}

// One fresh runtime session per transport attempt.
managed_runtime_begin :: proc(serve: ^Managed_Serve, root: string, run_id: u64) -> bool {
	if !runtime_server_init(&serve.runtime, root, run_id, managed_runtime_read, rawptr(serve)) {return false}
	session := &serve.runtime.session
	mounted := runtime_server_mount_ok(&serve.runtime)
	return rs.rs_prepare(session, mounted) && mounted && rs.rs_bind(session, true) && rs.rs_begin(session)
}

managed_runtime_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Managed_Serve)ctx
	if serve == nil || !managed_identify(serve, headers) {return nil, false}
	if !rs.rs_identify(&serve.runtime.session, true) {
		serve.live = false
		return nil, false
	}
	return runtime_principal(&serve.runtime), true
}

// The run store is read only after the final gate.
@(private = "file")
managed_runtime_read :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_Status, bool) {
	serve := cast(^Managed_Serve)ctx
	if !managed_dispatch(serve, {.Session_Status}) {return {}, false}
	return serve.read(serve.read_ctx, root, id)
}

managed_runtime_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	serve := cast(^Managed_Serve)ctx
	if serve == nil || !serve.live || principal == nil || principal != runtime_principal(&serve.runtime) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	serve.live = false
	response, err := runtime_server_execute_proc(rawptr(&serve.runtime), principal, body, limits, allocator)
	if serve.denied {
		gql.destroy_response(&response, allocator)
		return gql.error_response(.Forbidden, allocator = allocator), .None
	}
	return response, err
}

@(private = "file")
managed_serve_run :: proc(opts: Managed_Options, start: time.Tick) -> int {
	serve := new(Managed_Serve)
	defer free(serve)
	if err := managed_serve_init(serve, opts); err != .None {
		return catalog_serve_fail(keylocal_error_text(err), 1)
	}

	listener, port, lerr := transport.listen(0)
	if lerr != nil {return catalog_serve_fail("bind", 1)}
	defer transport.close_listener(listener)
	ep, eerr := net.bound_endpoint(listener)
	addr, is4 := ep.address.(net.IP4_Address)
	if eerr != nil || !is4 || addr != net.IP4_Loopback || ep.port != port || port < 1 || port > 65535 {return catalog_serve_fail("bind", 1)}
	serve.authority_len = catalog_serve_authority(serve.authority[:], port)
	line: [64]u8
	n := 0
	for s in ([]string{"http://", string(serve.authority[:serve.authority_len]), "/graphql\n"}) {n += copy(line[n:], s)}
	if !pdfcli.write_all(.Out, string(line[:n])) {return catalog_serve_fail("announce", 1)}

	code := 0
	for served := 0; served < CATALOG_SERVE_MAX_ATTEMPTS; {
		switch catalog_serve_wait(listener, start) {
		case .Expired:
			return 124
		case .Failed:
			return catalog_serve_fail("accept", 1)
		case .Idle:
			continue
		case .Ready:
		}
		serr: transport.Serve_Error
		if opts.host == .Catalog {
			_, serr = transport.serve_one_with_executor(listener, managed_catalog_execute_proc, rawptr(serve), managed_catalog_identify, rawptr(serve), flowapi.service_limits(), context.allocator)
		} else {
			if !managed_runtime_begin(serve, opts.root, opts.run_id) {return catalog_serve_fail("mount", 1)}
			_, serr = transport.serve_one_with_executor(listener, managed_runtime_execute_proc, rawptr(serve), managed_runtime_identify, rawptr(serve), runtime_limits(), context.allocator)
			session := &serve.runtime.session
			if session.read == .Granted {_ = rs.rs_settle(session, false)}
			_ = rs.rs_finish(session, serr == .None || serr == .Io)
		}
		serve.live = false
		if serve.fault {return catalog_serve_fail("key store unavailable", 1)}
		if serr != .None && serr != .Io {return catalog_serve_fail("serve", 1)}
		code = 1 if serr == .Io else 0
		served += 1
	}
	return code
}

// Entry for argv after `workflow serve` when it begins with --managed.
managed_serve_main :: proc(tail: []string) -> int {
	if len(tail) == 2 && tail[0] == "--managed" && tail[1] == "--help" {
		return 0 if pdfcli.write_all(.Out, MANAGED_HELP) else 1
	}
	if len(tail) == 3 && tail[0] == "--managed" && tail[2] == "--help" {
		switch tail[1] {
		case "catalog":
			return 0 if pdfcli.write_all(.Out, MANAGED_CATALOG_HELP) else 1
		case "runtime":
			return 0 if pdfcli.write_all(.Out, MANAGED_RUNTIME_HELP) else 1
		}
	}
	opts, ok := managed_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, MANAGED_USAGE)
		return 2
	}
	start := time.tick_now()
	if !catalog_serve_signals() {return catalog_serve_fail("signal", 1)}
	catalog_serve_arm_backstop()
	return managed_serve_run(opts, start)
}
