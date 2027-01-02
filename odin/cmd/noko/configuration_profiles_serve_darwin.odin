#+build darwin
package main

// Profile catalog mode of `noko workflow serve`:
//
//   noko workflow serve --configuration-profiles --profile-dir ROOT --allow GRANT --once
//
// One authenticated loopback GraphQL request against the profile catalog of
// one private localconfig root. Any argument equal to
// --configuration-profiles (without --catalog) selects this mode, so mixed
// forms exit 2 here before stdin, any store or a bind. The listener, deadline,
// token and release loop are shared with the other hosts in
// oneshot_darwin.odin. This mode is independent of `--configuration`.

import "core:mem"
import "core:time"
import cp "../../configprofiles"
import localconfig "../../localconfig"
import pdfcli "../../pdfcli"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

CONFIG_PROFILES_USAGE :: "usage: noko workflow serve --configuration-profiles --profile-dir ROOT --allow read|create-profile|switch-profile|remove-profile --once\n"
CONFIG_PROFILES_HELP :: `usage: noko workflow serve --configuration-profiles --profile-dir ROOT --allow read|create-profile|switch-profile|remove-profile --once
Serve one request against the profile catalog of one private root on 127.0.0.1
over GraphQL. ROOT is an existing private (0700) absolute directory that already
holds an initialized "default" profile:
  noko config init --profile-dir ROOT --profile default
stdin carries exactly 64 lowercase hex characters and one LF, then EOF. The
request sends it as "Authorization: Bearer <secret>". On success stdout receives
one line, http://127.0.0.1:PORT/graphql. Exactly one request is served, even if
it is denied. The server stops after 60 seconds.
Each grant mounts exactly one field:
  read            query { configuration { profile revision profiles } }
  create-profile  mutation { createProfileConfiguration(input: I) { ... } }
  switch-profile  mutation { switchProfileConfiguration(input: I) { ... } }
  remove-profile  mutation { removeProfileConfiguration(input: I) { ... } }
I is a ProfileConfigurationInput with expectedRevision: Int!, expectedProfile:
String! and name: String!. Use literals or typed variables. Both expected values
must match the stored ones. No aliases, fragments or directives.
Names match [a-z][a-z0-9_-]{0,31}. At most 256 profiles. The revision is at
most 2147483647 and every success adds one. Limits: body 32 KiB, document
8 KiB, response 64 KiB.
Errors: CONFIGURATION_CONFLICT, INVALID_CONFIGURATION,
CONFIGURATION_UNAVAILABLE (busy) and CONFIGURATION_IO_FAILURE.
After CONFIGURATION_IO_FAILURE or a lost reply, read the configuration before
retrying. A removed profile keeps its files. Creating the name again makes a
fresh store with default settings.
`

Config_Profiles_Options :: struct {
	root:  string, // borrowed from argv
	grant: cp.Grant,
}

// Match the borrowed tail literally, or `--configuration-profiles --help`.
config_profiles_parse :: proc(tail: []string) -> (opts: Config_Profiles_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--configuration-profiles" && tail[1] == "--help" {return {}, true, true}
	if len(tail) != 6 || tail[0] != "--configuration-profiles" || tail[1] != "--profile-dir" || tail[3] != "--allow" || tail[5] != "--once" {
		return {}, false, false
	}
	grant := cp.grant_of(tail[4])
	if !localconfig.valid_root(tail[2]) || grant == .None {return {}, false, false}
	return Config_Profiles_Options{root = tail[2], grant = grant}, false, true
}

Config_Profiles_Serve :: struct {
	root:       string,
	grant:      cp.Grant,
	session:    rs.Runtime_Session,
	principal:  u8, // its address is the one principal of this launch
	shot:       Oneshot,
}

// Absent Origin or one that equals the bound origin, then the shared contract:
// one matching Bearer and one exact Host.
config_profiles_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Config_Profiles_Serve)ctx
	if serve == nil || serve.shot.authority_len == 0 {return nil, false}
	if !service_origin_ok(headers, string(serve.shot.authority[:serve.shot.authority_len])) {return nil, false}
	return oneshot_identify(&serve.shot, headers, arena)
}

// Admit without effects, then spend the one dispatch on the operation.
config_profiles_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	serve := cast(^Config_Profiles_Serve)ctx
	if serve == nil || principal == nil || principal != rawptr(&serve.principal) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	req, refusal, admitted := cp.admit(serve.grant, principal, body, limits, allocator)
	if !admitted {
		_ = rs.rs_check(&serve.session, false)
		return refusal, .None
	}
	if !rs.rs_check(&serve.session, true) || !rs.rs_dispatch(&serve.session) {
		return gql.error_response(.Forbidden, allocator = allocator), .None
	}
	response, confirmed := cp.run(serve.root, &req, limits, allocator)
	_ = rs.rs_settle(&serve.session, confirmed)
	return response, .None
}

@(private = "file")
config_profiles_mount_proc :: proc(ctx: rawptr) -> bool {
	return true // the schema is built and mounted per admitted request
}

// Entry for argv after `workflow serve` that names --configuration-profiles.
config_profiles_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := config_profiles_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, CONFIG_PROFILES_USAGE)
		return 2
	}
	if help {return 0 if pdfcli.write_all(.Out, CONFIG_PROFILES_HELP) else 1}
	start := time.tick_now()
	if !catalog_serve_signals() {return catalog_serve_fail("signal", 1)}
	catalog_serve_arm_backstop()
	return config_profiles_run(opts, start)
}

@(private = "file")
config_profiles_run :: proc(opts: Config_Profiles_Options, start: time.Tick) -> int {
	serve: Config_Profiles_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	serve.root, serve.grant = opts.root, opts.grant
	rs.rs_init(&serve.session)
	defer oneshot_close(&serve.shot, &serve.session)
	serve.shot.session = &serve.session
	serve.shot.principal = rawptr(&serve.principal)
	return oneshot_run(
		&serve.shot, &serve.session, config_profiles_mount_proc, rawptr(&serve),
		config_profiles_execute_proc, rawptr(&serve), config_profiles_identify, rawptr(&serve),
		runtime_limits(), start,
	)
}
