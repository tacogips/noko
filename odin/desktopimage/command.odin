package desktopimage

import dd "../desktopdelivery"
import "core:strings"

IMAGE_COMMAND_HELP :: "Usage: noko-desktop-image --help\n" +
	"       noko-desktop-image produce --build PIN --bundle PIN --request SHA256\n" +
	"       noko-desktop-image verify --manifest SHA256 --request SHA256\n" +
	"       noko-desktop-image handoff --manifest SHA256 --request SHA256\n"

IMAGE_COMMAND_DRY_RUN_ENV :: "NOKO_PACKAGING_DRY_RUN"

Image_Command_Verb :: enum { Invalid, Help, Produce, Verify, Handoff }
Command_Request_Digest :: distinct dd.Digest
Command_Manifest_Digest :: distinct dd.Digest

Image_Command :: struct {
	verb: Image_Command_Verb,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	request: Command_Request_Digest,
	manifest: Command_Manifest_Digest,
}

Image_Command_Decision :: enum { Invalid, Usage, Denied, Help, Read_Authority }

Image_Command_Completion :: enum {
	Incomplete, Help_Written, Candidate_Closed, Observations_Complete, Handoff_Complete,
}

Image_Command_Exit :: enum int { Success = 0, Failure = 1, Usage = 2 }

// args excludes argv[0]. Borrows it only for the call. Failure returns an empty
// command. No allocation, environment lookup, descriptor or output access.
parse_image_command :: proc(args: []string) -> (Image_Command, bool) {
	switch len(args) {
	case 1:
		if args[0] == "--help" do return {verb = .Help}, true
	case 7:
		if args[0] != "produce" || args[1] != "--build" ||
		   args[3] != "--bundle" || args[5] != "--request" {
			return {}, false
		}
		build_id, build_digest, build_ok := command_pin(args[2])
		bundle_id, bundle_digest, bundle_ok := command_pin(args[4])
		request: Command_Request_Digest
		if !build_ok || !bundle_ok || !command_hex(args[6], request[:]) do return {}, false
		return {
			verb = .Produce, build = {build_id, build_digest},
			bundle = {bundle_id, bundle_digest}, request = request,
		}, true
	case 5:
		verb: Image_Command_Verb
		switch args[0] {
		case "verify":  verb = .Verify
		case "handoff": verb = .Handoff
		case:           return {}, false
		}
		if args[1] != "--manifest" || args[3] != "--request" do return {}, false
		manifest: Command_Manifest_Digest
		request: Command_Request_Digest
		if !command_hex(args[2], manifest[:]) || !command_hex(args[4], request[:]) do return {}, false
		return {verb = verb, request = request, manifest = manifest}, true
	}
	return {}, false
}

// The entry point calls the parser first. After valid syntax, supply the
// presence of IMAGE_COMMAND_DRY_RUN_ENV, including a present empty value.
// Read_Authority permits entering the authority reader only.
decide_image_command :: proc(command: Image_Command, dry_run_present: bool) -> Image_Command_Decision {
	if !command_shape_valid(command) do return .Usage
	if dry_run_present do return .Denied
	if command.verb == .Help do return .Help
	return .Read_Authority
}

// Use the actual completion and the primary, cleanup and output errors. Only
// the host can report completion after doing the work and checking cleanup.
image_command_exit_status :: proc(
	command: Image_Command, decision: Image_Command_Decision, completion: Image_Command_Completion,
	primary, cleanup, output: dd.Error,
) -> Image_Command_Exit {
	if decision == .Usage do return .Usage
	if primary != .None || cleanup != .None || output != .None do return .Failure
	if !command_shape_valid(command) do return .Failure
	switch decision {
	case .Help:
		if command.verb == .Help && completion == .Help_Written do return .Success
	case .Read_Authority:
		#partial switch command.verb {
		case .Produce:
			if completion == .Candidate_Closed do return .Success
		case .Verify:
			if completion == .Observations_Complete do return .Success
		case .Handoff:
			if completion == .Handoff_Complete do return .Success
		}
	case .Invalid, .Denied, .Usage:
	}
	return .Failure
}

@(private)
command_shape_valid :: proc(command: Image_Command) -> bool {
	switch command.verb {
	case .Help:
		return command == (Image_Command{verb = .Help})
	case .Produce:
		return command.build.generation != {} && command.build.digest != {} &&
		       command.bundle.generation != {} && command.bundle.digest != {} &&
		       command.request != {} && command.manifest == {}
	case .Verify, .Handoff:
		return command.build == (dd.Build_Pin{}) && command.bundle == (dd.Bundle_Pin{}) &&
		       command.request != {} && command.manifest != {}
	case .Invalid:
		return false
	}
	return false
}

@(private)
command_pin :: proc(text: string) -> (dd.ID, dd.Digest, bool) {
	if len(text) != 97 || text[32] != ':' do return {}, {}, false
	generation: dd.ID
	digest: dd.Digest
	if !command_hex(text[:32], generation[:]) || !command_hex(text[33:], digest[:]) do return {}, {}, false
	return generation, digest, true
}

@(private)
command_hex :: proc(text: string, dest: []u8) -> bool {
	if len(text) != 2 * len(dest) do return false
	nonzero := false
	for i in 0..<len(dest) {
		alphabet :: "0123456789abcdef"
		hi := strings.index_byte(alphabet, text[2*i])
		lo := strings.index_byte(alphabet, text[2*i+1])
		if hi < 0 || lo < 0 do return false
		dest[i] = u8(hi * 16 + lo)
		nonzero = nonzero || dest[i] != 0
	}
	return nonzero
}
