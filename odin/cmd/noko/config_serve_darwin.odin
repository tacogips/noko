#+build darwin
package main

// Configuration mode of `noko workflow serve`:
//
//   noko workflow serve --configuration --profile-dir ROOT --profile NAME --allow read|update-appearance --once
//
// One authenticated loopback GraphQL request over one operator-selected local
// profile with one capability. The mode is selected by a leading
// --configuration, after the --catalog dispatch. Every other spelling exits 2
// before stdin is read, a file is touched or anything binds. The launch order,
// one-attempt lifetime and release order live in oneshot_darwin.odin.

import "core:mem"
import "core:time"
import cg "../../configgraph"
import lc "../../localconfig"
import pdfcli "../../pdfcli"
import "../../../vendor/odin-graphql/graphql/transport"

CONFIG_SERVE_USAGE :: "usage: noko workflow serve --configuration --profile-dir ROOT --profile NAME --allow read|update-appearance --once\n"
CONFIG_SERVE_HELP :: `usage: noko workflow serve --configuration --profile-dir ROOT --profile NAME --allow read --once
       noko workflow serve --configuration --profile-dir ROOT --profile NAME --allow update-appearance --once
Serve one local profile on 127.0.0.1 over GraphQL. ROOT is an existing private
(0700) absolute directory and NAME matches [a-z][a-z0-9_-]{0,31}, as for
"noko config". Nothing is read from HOME, XDG or the environment, and no other
profile is listed or opened.
grants (exactly one):
  read                 query { configuration { ... } } and nothing else
  update-appearance    mutation updateAppearanceConfiguration and nothing else
stdin carries exactly 64 lowercase hex characters and one LF, then EOF; the
request sends it as "Authorization: Bearer <secret>". On success stdout
receives one line, http://127.0.0.1:PORT/graphql. Exactly one request is
served and any refusal spends it. The server stops after 60 seconds (hard
alarm at 61). Limits: 32 KiB body, 8 KiB document, one root field without
aliases and at most 64 KiB of response.
colorScheme is light, dark or system in any ASCII letter case on input. A
profile without a stored value reads as system.
examples:
  query { configuration { profile revision profiles appearance { colorScheme } } }
  mutation { updateAppearanceConfiguration(input: {expectedProfile: "dev",
    expectedRevision: "1", colorScheme: "DARK"}) { revision appearance { colorScheme } } }
A refused, stale, busy or unconfirmed request answers with a fixed error and no
data. After a lost or uncertain reply, read again with a new launch before
another change.
`

Config_Serve_Options :: struct {
	loc:   lc.Locator, // owns its bytes
	grant: cg.Grant,
}

// Match the borrowed tail literally. help is true only for
// `--configuration --help`.
config_serve_parse :: proc(tail: []string) -> (opts: Config_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--configuration" && tail[1] == "--help" { return {}, true, true }
	if len(tail) != 8 || tail[0] != "--configuration" || tail[1] != "--profile-dir" || tail[3] != "--profile" || tail[5] != "--allow" || tail[7] != "--once" {
		return {}, false, false
	}
	grant: cg.Grant
	switch tail[6] {
	case "read": grant = .Read
	case "update-appearance": grant = .Update_Appearance
	case: return {}, false, false
	}
	loc, r := lc.resolve(tail[2], tail[4])
	if r != .None { return {}, false, false }
	return Config_Serve_Options{loc = loc, grant = grant}, false, true
}

Config_Serve :: struct {
	server:     Config_Server,
	using shot: Oneshot,
}

// Identify only a request carrying the launch bearer for this authority.
config_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Config_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = config_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
config_serve_close :: proc(serve: ^Config_Serve) {
	cg.gate_retire(&serve.server.gate)
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
config_mount_proc :: proc(ctx: rawptr) -> bool {
	return config_server_mount_ok(cast(^Config_Server)ctx)
}

// Entry for argv after `workflow serve` when it begins with --configuration.
config_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := config_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, CONFIG_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, CONFIG_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return config_serve_run(opts, start)
}

@(private = "file")
config_serve_run :: proc(opts: Config_Serve_Options, start: time.Tick) -> int {
	serve: Config_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !config_server_init(&serve.server, opts.loc, opts.grant) {
		return catalog_serve_fail("operands", 1)
	}
	serve.server.start = start
	defer config_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = config_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, config_mount_proc, rawptr(&serve.server),
		config_server_execute_proc, rawptr(&serve.server), config_serve_identify, rawptr(&serve),
		config_limits(), start,
	)
}
