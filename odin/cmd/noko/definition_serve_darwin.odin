#+build darwin
package main

// `noko workflow definition serve`: the dedicated loopback listener. Without
// --public-contract it serves the compatibility schema of definitionapi. With
// it the same endpoint serves the public contract of definitiongraphql. The
// host flag decides at startup. Request text is never inspected for routing.

import "core:mem"
import "core:net"
import "core:sys/posix"
import "core:time"
import catalog "../../catalog"
import definitionapi "../../definitionapi"
import dg "../../definitiongraphql"
import pdfcli "../../pdfcli"
import "../../../vendor/odin-graphql/graphql/transport"

DEFINITION_SERVE_USAGE :: "usage: noko workflow definition serve [--once] --read [--source] [--author] [--public-contract [--source-file NAME=PATH]... [--allow-source-export]]\n"

Definition_Serve_Options :: struct {
	caller:                              catalog.Caller,
	once, public_contract, allow_export: bool,
	sources:                             [DEFINITION_SOURCE_LIMIT]string, // borrowed argv
	source_count:                        int,
}

Definition_Serve :: struct {
	api:           definitionapi.Api,
	who:           rawptr, // the principal of the schema that is served
	token:         [CATALOG_SERVE_TOKEN_BYTES]u8,
	authority:     [32]u8,
	authority_len: int,
}

definition_serve_parse :: proc(tail: []string) -> (options: Definition_Serve_Options, ok: bool) {
	for i := 0; i < len(tail); i += 1 {
		target: ^bool
		switch tail[i] {
		case "--once": target = &options.once
		case "--read": target = &options.caller.read
		case "--source": target = &options.caller.source
		case "--author": target = &options.caller.author
		case "--public-contract": target = &options.public_contract
		case "--allow-source-export": target = &options.allow_export
		case "--source-file":
			if i + 1 >= len(tail) || options.source_count >= DEFINITION_SOURCE_LIMIT {return {}, false}
			i += 1
			options.sources[options.source_count] = tail[i]
			options.source_count += 1
			continue
		case: return {}, false
		}
		if target^ {return {}, false}
		target^ = true
	}
	if !options.caller.read {return {}, false}
	if !options.public_contract && (options.allow_export || options.source_count > 0) {return {}, false}
	options.caller.principal = "local"
	return options, true
}

definition_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Definition_Serve)ctx
	if serve == nil || serve.authority_len == 0 {return nil, false}
	if !serve_bearer_ok(headers, string(serve.authority[:serve.authority_len]), &serve.token) {return nil, false}
	return serve.who, true
}

definition_serve_main :: proc(tail: []string) -> int {
	options, ok := definition_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, DEFINITION_SERVE_USAGE)
		return 2
	}
	start := time.tick_now()
	if !catalog_serve_signals() {return catalog_serve_fail("signal", 1)}
	catalog_serve_arm_backstop()
	serve := new(Definition_Serve)
	defer {mem.zero_explicit(serve, size_of(Definition_Serve)); free(serve)}
	if !catalog_serve_secret(&serve.token) {return catalog_serve_fail("secret", 1)}
	root, valid_root := catalog_read_root()
	if !valid_root {return catalog_serve_fail("root", 1)}
	defer catalog_close_root(root)

	execute: transport.Execute_Proc
	execute_ctx: rawptr
	limits := definitionapi.limits()
	host: ^Definition_Host
	defer if host != nil {
		definition_host_destroy(host)
		free(host)
	}
	if options.public_contract {
		host = new(Definition_Host)
		definition_host_init(host, root, options.caller, options.allow_export, context.allocator)
		if options.source_count > 0 {
			project := catalog_project_directory()
			if project < 0 {return catalog_serve_fail("source", 1)}
			defer _ = posix.close(posix.FD(project))
			for binding in options.sources[:options.source_count] {
				if !definition_host_bind(host, project, binding) {return catalog_serve_fail("source", 1)}
			}
		}
		serve.who = dg.principal(&host.api)
		execute, execute_ctx, limits = dg.transport_execute, rawptr(&host.api), dg.limits()
	} else {
		definitionapi.init(&serve.api, root, options.caller, context.allocator)
		serve.who = definitionapi.principal(&serve.api)
		execute, execute_ctx = definitionapi.transport_execute, rawptr(&serve.api)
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
	for s in ([]string{"http://", string(serve.authority[:serve.authority_len]), "/graphql\n"}) {copy(line[n:], s); n += len(s)}
	if !pdfcli.write_all(.Out, string(line[:n])) {return catalog_serve_fail("announce", 1)}

	attempts := 1 if options.once else CATALOG_SERVE_MAX_ATTEMPTS
	code := 0
	for served := 0; served < attempts; {
		switch catalog_serve_wait(listener, start) {
		case .Expired: return 124
		case .Failed: return catalog_serve_fail("accept", 1)
		case .Idle: continue
		case .Ready:
		}
		_, serr := transport.serve_one_with_executor(listener, execute, execute_ctx, definition_serve_identify, rawptr(serve), limits, context.allocator)
		if serr != .None && serr != .Io {return catalog_serve_fail("serve", 1)}
		code = 1 if serr == .Io else 0
		served += 1
	}
	return code
}
