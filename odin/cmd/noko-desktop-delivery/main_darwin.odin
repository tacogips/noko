#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

main :: proc() {
	os.exit(run(os.args[1:]))
}

run :: proc(args: []string) -> int {
	dry: Maybe(string)
	if len(args) > 0 && args[0] == "package" {
		if setting := posix.getenv("NOKO_PACKAGING_DRY_RUN"); setting != nil do dry = string(setting)
	}
	request, valid := parse_request(args, dry)
	if !valid {
		_ = write_output(2, "Invalid delivery arguments. Use --help.\n")
		return 2
	}
	if request.verb == .Help {
		base, _, _ := strings.partition(dd.USAGE, "  status\n")
		return 0 if write_output(1, base) && write_output(1, local.INSTALL_HELP) &&
			write_output(1, "\n") && write_output(1, dd.PACKAGE_HELP) else 1
	}

	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	session := Session{request = request}
	result := Result{provisioning = .Unprovisioned}
	if err := open_session(&session, args); err != .None {
		result.outcome = refused(err)
	} else {
		result = dispatch(&session, allocator)
	}
	result.outcome = with_cleanup(result.outcome, local.root_close(&session.root))
	result.outcome = with_cleanup(result.outcome, local.workspace_close(&session.workspace))
	result.outcome = with_cleanup(result.outcome, local.workspace_close(&session.run))
	// Closing the inherited channel lets the launcher collect output and exit.
	result.outcome = with_cleanup(result.outcome, close_inherited(request.verb))
	return report(request, result, allocator)
}

close_inherited :: proc(verb: dd.Verb) -> dd.Error {
	err: dd.Error
	for fd in WORKSPACE_FD..=TOOLCHAIN_FD {
		if fd == CHANNEL_FD || (fd >= SOURCE_FD && verb != .Build) do continue
		if posix.fcntl(fd, .GETFD) >= 0 && close_error(fd) != .None do err = .IO
	}
	if posix.fcntl(CHANNEL_FD, .GETFD) >= 0 && close_error(CHANNEL_FD) != .None do err = .IO
	return err
}

Result :: struct {
	outcome: dd.Outcome,
	step: dd.Step,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	version: string,
	build_number: u64,
	tree_digest: dd.Digest,
	provisioning: dd.Provisioning,
	plan: dd.Plan,
	cask: string,
}

dispatch :: proc(s: ^Session, allocator: mem.Allocator) -> (result: Result) {
	r := s.request
	result.provisioning = .Unprovisioned
	switch r.verb {
	case .Invalid, .Help:
		result.outcome = refused(.Invalid)
	case .Build:
		result.build, result.outcome = local.build(&s.workspace, r.build_request)
		result.version, result.build_number = r.build_request.version, r.build_request.build_number
		if succeeded(result.outcome) {
			if err := pinned_build_images(s, result.build); err != .None do result.outcome.primary = err
		}
	case .Stage:
		return stage_bundle(s, allocator)
	case .Inspect, .Package:
		return describe_bundle(s, r.bundle, allocator)
	case .Status, .Install, .Rollback, .Uninstall, .Recover:
		if r.verb == .Install {
			_, result.outcome = local.inspect_staged(&s.workspace, r.bundle, allocator)
			if !succeeded(result.outcome) do return
			result.bundle = r.bundle
		}
		if r.verb == .Status {
			result.outcome = local.apply(&s.root, &s.workspace, r, nil)
		} else if r.review == {} {
			result.step, result.outcome = local.install_preview(&s.root, &s.workspace, r)
		} else {
			result.outcome = local.apply(&s.root, &s.workspace, r, &s.grant)
		}
		if result.outcome.state.current != {} && result.outcome.state.current == s.current_description {
			result.version = string(s.version[:s.version_size])
			result.build_number = s.current_build_number
		}
	}
	return
}

stage_bundle :: proc(s: ^Session, allocator: mem.Allocator) -> (result: Result) {
	result.provisioning = .Unprovisioned
	if s.ticket.nonce == {} do return {outcome = refused(.Authority), provisioning = .Unprovisioned}
	if err := pinned_build_images(s, s.request.build); err != .None {
		result.outcome = refused(err)
		return
	}
	icon, err := workspace_file(s, "NokoAppIcon.icns", dd.MAX_ICON_BYTES, allocator)
	if err != .None {
		result.outcome = refused(err)
		return
	}
	metadata := dd.Metadata{icon, s.ticket.icon_digest}
	if err = dd.validate_icon(metadata, allocator); err != .None {
		result.outcome = refused(err)
		return
	}
	result.bundle, result.outcome = local.stage(&s.workspace, s.request.build, metadata)
	if succeeded(result.outcome) {
		bundle, observed := local.inspect_staged(&s.workspace, result.bundle, allocator)
		result.outcome = with_cleanup(result.outcome, observed.cleanup)
		if !succeeded(observed) {
			result.outcome.primary = outcome_error(observed)
		} else {
			result.version, result.build_number, result.tree_digest = bundle.version, bundle.build_number, bundle.tree_digest
		}
	}
	return
}

describe_bundle :: proc(s: ^Session, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (result: Result) {
	result.bundle, result.provisioning = pin, .Unprovisioned
	bundle: dd.Bundle
	bundle, result.outcome = local.inspect_staged(&s.workspace, pin, allocator)
	if !succeeded(result.outcome) do return
	result.version, result.build_number, result.tree_digest = bundle.version, bundle.build_number, bundle.tree_digest
	if s.request.verb != .Package do return
	leaf: [256]u8
	copy(leaf[:], s.request.signing_file)
	bytes, read_error := workspace_file(s, cstring(raw_data(leaf[:])), dd.MAX_RECORD_BYTES, allocator)
	if read_error != .None {
		result.outcome = refused(read_error)
		return
	}
	intent, parsed := dd.parse_signing_intent(string(bytes))
	if parsed != .None {
		result.outcome = refused(parsed)
		return
	}
	// inspect_staged already authenticates the whole sidecar against pin.
	// plan_package's narrower contract equates the input pin and tree digest.
	plan, planned := dd.plan(&bundle, intent, allocator)
	if planned != .None {
		result.outcome = refused(planned)
		return
	}
	result.plan, result.provisioning = plan, plan.provisioning
	if plan.provisioning == .Plan_Only {
		cask, rendered := dd.render_cask(.Planned_DMG, {version = bundle.version}, allocator)
		if rendered != .None {
			result.outcome = refused(rendered)
			return
		}
		result.cask = cask
	}
	return
}

write_output :: proc(fd: posix.FD, text: string) -> bool {
	bytes := transmute([]u8)text
	for len(bytes) > 0 {
		n := posix.write(fd, raw_data(bytes), uint(len(bytes)))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return false
		bytes = bytes[int(n):]
	}
	return true
}

diagnostic :: proc(verb: dd.Verb, outcome: dd.Outcome) {
	line: [256]u8
	_ = write_output(2, fmt.bprintf(line[:], "%s: %v (cleanup %v)\n", VERBS[verb], outcome.primary, outcome.cleanup))
}
