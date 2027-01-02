#+build darwin
package main

// `noko environment status|reload --instance`: argument decoding, output and
// exit mapping only (docs/migration/noko-environment-live-control.md). The
// running serve process owns every decision. Rejected input is never echoed.

import "../../envlive"
import ins "../../instances"
import "../../webhost"
import lw "../../localweb"
import pdfcli "../../pdfcli"
import flowrun "../../flowrun"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

Live_Args :: struct {
	verb:              envlive.Verb,
	identity, profile: string, // borrow argv
	json:              bool,
}

Live_Parse :: enum u8 {
	Ok,
	Usage,
	Invalid_Server,
	Remote_Unsupported,
}

// The offline local forms name --profile-dir and help stays with local_main.
environment_live_selected :: proc(args: []string) -> bool {
	if len(args) == 0 || (args[0] != "status" && args[0] != "reload") {return false}
	if len(args) == 2 && is_help_flag(args[1]) {return false}
	for arg in args[1:] {
		if arg == "--profile-dir" {return false}
	}
	return true
}

// http or https to a numeric loopback address or localhost, with no user part.
@(private = "file")
loopback_url :: proc(url: string) -> bool {
	rest: string
	switch {
	case strings.has_prefix(url, "http://"): rest = url[len("http://"):]
	case strings.has_prefix(url, "https://"): rest = url[len("https://"):]
	case: return false
	}
	hosts := [?]string{"127.0.0.1", "localhost", "[::1]"}
	for host in hosts {
		if !strings.has_prefix(rest, host) {continue}
		tail := rest[len(host):]
		if len(tail) > 0 && tail[0] == ':' {
			end := 1
			for end < len(tail) && tail[end] >= '0' && tail[end] <= '9' {end += 1}
			if end == 1 {return false}
			tail = tail[end:]
		}
		return tail == "" || tail[0] == '/'
	}
	return false
}

// args starts at the verb. Nothing is read, opened or resolved here.
environment_live_parse :: proc(args: []string) -> (parsed: Live_Args, result: Live_Parse) {
	if len(args) == 0 {return {}, .Usage}
	switch args[0] {
	case "status": parsed.verb = .Status
	case "reload": parsed.verb = .Reload
	case: return {}, .Usage
	}
	server, output: string
	have_server, have_identity, have_profile, have_output, have_token, bad: bool
	parsed.profile = "default"
	i := 1
	for i < len(args) {
		flag, value := args[i], ""
		attached := false
		if at := strings.index_byte(flag, '='); at >= 0 {
			flag, value, attached = args[i][:at], args[i][at + 1:], true
		}
		switch flag {
		case "--instance", "--profile", "--output", "--server", "--auth-token-file":
		case:
			bad = true
			i += 1
			continue
		}
		if !attached {
			if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") {
				bad = true
				i += 1
				continue
			}
			i += 1
			value = args[i]
		}
		i += 1
		switch flag {
		case "--instance":
			bad ||= have_identity
			parsed.identity, have_identity = value, true
		case "--profile":
			bad ||= have_profile
			parsed.profile, have_profile = value, true
		case "--output":
			bad ||= have_output
			output, have_output = value, true
		case "--server":
			bad ||= have_server
			if have_server && !loopback_url(server) {continue}
			server, have_server = value, true
		case "--auth-token-file":
			have_token = true
		}
	}
	// A foreign server is named as such even when other operands are missing.
	if have_server && !loopback_url(server) {return {}, .Invalid_Server}
	if have_server || have_token {return {}, .Remote_Unsupported}
	if have_output {
		switch output {
		case "text":
		case "json": parsed.json = true
		case: return {}, .Usage
		}
	}
	if bad || !have_identity || !ins.public_id(parsed.identity) {return {}, .Usage}
	if !lw.profile_valid(parsed.profile) || !ins.public_id(parsed.profile) {return {}, .Usage}
	return parsed, .Ok
}

// Identities and names use a restricted alphabet, so no value needs escaping.
environment_live_render :: proc(b: ^strings.Builder, identity: string, names: envlive.Names, generation: u64, json: bool) {
	copied := names
	digits: [24]u8
	number := strconv.write_uint(digits[:], generation, 10)
	if json {
		strings.write_string(b, `{"instance":"`)
		strings.write_string(b, identity)
		strings.write_string(b, `","names":[`)
		for i in 0 ..< int(copied.count) {
			if i > 0 {strings.write_byte(b, ',')}
			strings.write_byte(b, '"')
			strings.write_string(b, envlive.name_string(&copied.items[i]))
			strings.write_byte(b, '"')
		}
		strings.write_string(b, `],"generation":`)
		strings.write_string(b, number)
		strings.write_string(b, "}\n")
		return
	}
	strings.write_string(b, "instance: ")
	strings.write_string(b, identity)
	strings.write_string(b, "\ngeneration: ")
	strings.write_string(b, number)
	strings.write_string(b, "\nnames:")
	for i in 0 ..< int(copied.count) {
		strings.write_string(b, " " if i == 0 else ",")
		strings.write_string(b, envlive.name_string(&copied.items[i]))
	}
	strings.write_byte(b, '\n')
}

@(private = "file")
live_code_reason := [webhost.Control_Code]string {
	.Ok               = "ok",
	.Bad_Request      = "control_bad_request",
	.Profile_Mismatch = "profile_mismatch",
	.Unconfigured     = "instance_store_unconfigured",
	.Revoked          = "authority_revoked",
	.Not_Found        = "instance_not_found",
	.Stale            = "instance_stale",
	.Binding_Changed  = "instance_binding_changed",
	.Conflict         = "instance_conflict",
	.Invalid_Data     = "instance_invalid",
	.Exhausted        = "generation_exhausted",
	.Capacity         = "capacity",
	.Busy             = "store_busy",
	.Unsafe_Store     = "store_unsafe",
	.Corrupt_Store    = "store_corrupt",
	.Unsupported      = "store_unsupported",
	.Resource         = "resource",
	.Store_IO         = "store_io",
	.Stopping         = "app_stopping",
}

@(private = "file")
live_error_reason := [webhost.Control_Error]string {
	.None              = "ok",
	.Not_Running       = "app_not_running",
	.Unsafe            = "control_unsafe",
	.Stale_Publication = "publication_stale",
	.Timeout           = "control_timeout",
	.Invalid_Reply     = "control_invalid_reply",
}

@(private = "file")
live_fail :: proc(verb: envlive.Verb, reason: string) -> int {
	_ = pdfcli.write_all(.Err, "noko: error: environment.status: " if verb == .Status else "noko: error: environment.reload: ")
	_ = pdfcli.write_all(.Err, reason)
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

environment_live_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	parsed, result := environment_live_parse(args)
	switch result {
	case .Ok:
	case .Usage: return fail_usage()
	case .Invalid_Server:
		_ = pdfcli.write_all(.Err, "noko: error: invalid server URL\n")
		return 2
	case .Remote_Unsupported:
		_ = pdfcli.write_all(.Err, "noko: error: usage: remote control is not supported\n")
		return 2
	}
	home := string(posix.getenv("HOME"))
	if len(home) == 0 || home[0] != '/' {return live_fail(parsed.verb, "app_not_running")}
	storage: [webhost.CONTROL_MAX + 1]u8
	reply, err := webhost.environment_control(home, parsed.profile, parsed.verb, parsed.identity, &storage)
	if err != .None {return live_fail(parsed.verb, live_error_reason[err])}
	if reply.code != .Ok {return live_fail(parsed.verb, live_code_reason[reply.code])}
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	environment_live_render(&b, reply.identity, reply.names, reply.generation, parsed.json)
	if !pdfcli.write_all(.Out, strings.to_string(b)) {
		_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}
