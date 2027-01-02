package main

import "core:os"
import "core:mem"
import "core:time"
import "core:sys/posix"
import "core:crypto/cert_store"
import exec "../../connectors/resend/execution"
import spec "../../connectors/resend/spec"
import storage "../../connectors/resend/storage"
import "../../connectors/transport"
import "../../flowrun"
import "../../guides"
import "../../pdfcli"

@(init, private = "file")
register_resend_cli :: proc "contextless" () {
	connector_cli_add({spec.FAMILY, resend_family_help, resend_family_run})
}

@(private = "file")
resend_family_help :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != spec.FAMILY {return 0, false}
	if code, help := resend_operation_help(args[1:]); help {return code, true}
	parsed, okay := spec.parse(args[1:])
	if !okay || parsed.mode != .Help {return 0, false}
	buffer: [8192]u8
	text, fits := guides.resend_help(buffer[:], parsed.id)
	if !fits {return 1, true}
	return help_write(text), true
}

@(private)
resend_cancel: transport.Cancel

@(private)
resend_stop :: proc "c" (_: posix.Signal) {
	transport.cancel(&resend_cancel)
}

@(private = "file")
resend_family_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != spec.FAMILY {return 0, false}
	if code, help := resend_family_help(args); help {return code, true}
	if code, snapshot := resend_snapshot_command(args[1:]); snapshot {return code, true}
	selection, valid := spec.parse(args[1:])
	if !valid {return service_error("noko: resend: invalid arguments\n", 2), true}
	flowrun.native_ignore_sigpipe()
	posix.signal(.SIGINT, resend_stop)
	posix.signal(.SIGTERM, resend_stop)
	return resend_main(&selection), true
}

@(private)
RESEND_FIXTURE :: #config(NOKO_RESEND_FIXTURE, false)

@(private)
Resend_Fixture :: struct {
	setup: transport.Test_Setup,
	grants: [2]transport.Test_Grant,
	roots: cert_store.Store,
	unix: i64,
}

@(private)
resend_setup_fixture :: proc(fixture: ^Resend_Fixture, env: ^exec.Environment) -> bool {
	when !RESEND_FIXTURE {
		return true
	} else {
		// Fixture binaries cannot reach an external provider. Both DNS routes
		// terminate at independently selected local TLS peers. Missing grants
		// are resolved by a synthetic nonpublic address and refused.
		if os.get_env("NOKO_RESEND_FIXTURE_HOME", context.temp_allocator) != env.home || env.home == "" {return false}
		fixture.setup.ctx = fixture
		fixture.setup.resolve = proc(_: rawptr, _: string, out: []transport.Address) -> int {
			out[0] = transport.ipv4(127, 0, 0, 1)
			return 1
		}
		wall := os.get_env("NOKO_RESEND_FIXTURE_NOW", context.temp_allocator)
		if wall != "" {
			unix, ok := spec.decimal(wall, max(i64))
			if !ok || unix == 0 {return false}
			fixture.unix = unix
			env.now = proc(ctx: rawptr) -> i64 {return (^Resend_Fixture)(ctx).unix}
			env.ctx = fixture
		}
		api, api_ok := spec.decimal(os.get_env("NOKO_RESEND_FIXTURE_API_PORT", context.temp_allocator), 65535)
		download, download_ok := spec.decimal(os.get_env("NOKO_RESEND_FIXTURE_DOWNLOAD_PORT", context.temp_allocator), 65535)
		n := 0
		if api_ok && api > 0 {
			fixture.grants[n] = {spec.HOST, {127, 0, 0, 1}, u16(api), false}
			n += 1
		}
		if download_ok && download > 0 {
			fixture.grants[n] = {"download.resend.test", {127, 0, 0, 1}, u16(download), false}
			n += 1
		}
		if n > 0 {
			cert_store.init(&fixture.roots)
			ca_path := os.get_env("NOKO_RESEND_FIXTURE_CA", context.temp_allocator)
			if !resend_fixture_ca(&fixture.roots, ca_path, env.home) {return false}
			fixture.setup.roots = &fixture.roots
			fixture.setup.grants = fixture.grants[:n]
		}
		env.routing = &fixture.setup
		return true
	}
}

@(private)
resend_main :: proc(selection: ^spec.Selection) -> int {
	home := os.get_env("HOME", context.temp_allocator)
	env := exec.Environment{home = home, cancel = &resend_cancel, deadline = time.tick_add(time.tick_now(), 30 * time.Second)}
	fixture: Resend_Fixture
	defer resend_destroy_fixture(&fixture)
	if !resend_setup_fixture(&fixture, &env) {return service_error("noko: resend: fixture refused\n", 3)}
	result: exec.Reply
	if selection.mode == .Login || selection.mode == .Account_Status || selection.mode == .Logout {
		value: string
		if selection.mode == .Login && selection.role != .Verifier {
			env_name := selection.env_name if selection.env_name != "" else "RESEND_API_KEY"
			value = os.get_env(env_name, context.allocator)
		}
		defer if len(value) > 0 {
			mem.zero_explicit(raw_data(value), len(value))
			delete(value)
		}
		result = exec.account_command(&env, selection, value)
	} else {
		result = exec.execute(&env, selection)
	}
	defer exec.reply_destroy(&result)
	if len(result.bytes) != 0 && (!pdfcli.write_all(.Out, string(result.bytes)) || !pdfcli.write_all(.Out, "\n")) {
		return service_error("noko: resend: output unavailable\n", 1)
	}
	return resend_exit(result.status)
}

@(private)
resend_exit :: proc(status: exec.Status) -> int {
	switch status {
	case .Ok: return 0
	case .Invalid: return service_error("noko: resend: invalid operation\n", 2)
	case .Denied: return service_error("noko: resend: authority or input refused\n", 3)
	case .Failed: return service_error("noko: resend: operation failed\n", 1)
	case .Outcome_Unknown: return service_error("noko: resend: outcome unknown\n", 4)
	case .Stopped: return 130
	}
	return 1
}

@(private)
resend_fixture_ca :: proc(roots: ^cert_store.Store, path, home: string) -> bool {
	ca, read := storage.read_file(path, 64*1024, within = home)
	defer storage.file_destroy(&ca)
	return read && cert_store.append_pem(roots, ca.bytes) == nil
}

@(private)
resend_destroy_fixture :: proc(fixture: ^Resend_Fixture) {
	when RESEND_FIXTURE {cert_store.destroy(&fixture.roots)}
}
