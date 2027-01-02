package desktopimage

import dd "../desktopdelivery"

IMAGE_COMMAND_OUTPUT_MAX_BYTES :: 4096

// The host maps its native outcome explicitly. Invalid is the zero value and
// cannot describe a public operation result.
Image_Command_Status :: enum u8 { Invalid, Complete, Refused, Failed, Unknown }
Image_Command_Publication :: enum u8 { None, Candidate, Moved_Pending, Recovery_Required }

Image_Command_Observations :: struct {
	attempt: dd.ID,
	request: Command_Request_Digest,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	manifest: Command_Manifest_Digest,
	image: dd.Digest,
}

// Supply only admitted or observed evidence. All-zero fields are unavailable.
// A Complete outcome requires checked local cleanup and a validated terminal
// issuance from the host. last is the last completed effect, not a requested
// effect. The host reports late failures and possible moves before projection.
Image_Command_Outcome :: struct {
	status: Image_Command_Status,
	phase: Phase,
	last: Effect,
	primary, cleanup: dd.Error,
	publication: Image_Command_Publication,
	observations: Image_Command_Observations,
}

// Owns its bytes by value. Keep this value alive while borrowing bytes[:size].
Image_Command_Output :: struct {
	bytes: [IMAGE_COMMAND_OUTPUT_MAX_BYTES]u8,
	size: int,
	completion: Image_Command_Completion,
}

// Project one stdout payload with no IO or allocation. Usage and denied help
// have no payload. Denied operations always use the fixed early denial result.
// Any projection error returns an empty output. The host checks the write and
// subsequent closes and passes actual errors to image_command_exit_status.
// Help_Written can only be supplied by the host after writing the help bytes.
project_image_command_output :: proc(
	command: Image_Command, decision: Image_Command_Decision, outcome: Image_Command_Outcome = {},
) -> (Image_Command_Output, dd.Error) {
	if decision == .Usage do return {}, .None
	if !command_shape_valid(command) do return {}, .Invalid

	switch decision {
	case .Help:
		if command.verb != .Help do return {}, .Invalid
		#assert(len(IMAGE_COMMAND_HELP) <= IMAGE_COMMAND_OUTPUT_MAX_BYTES)
		out: Image_Command_Output
		out.size = copy(out.bytes[:], IMAGE_COMMAND_HELP)
		return out, .None
	case .Denied:
		if command.verb == .Help do return {}, .None
		return command_output_line(command.verb, {status = .Refused, primary = .Authority}, .Incomplete)
	case .Read_Authority:
		if command.verb == .Help do return {}, .Invalid
	case .Invalid, .Usage:
		return {}, .Invalid
	case:
		return {}, .Invalid
	}

	completion, err := command_output_completion(command, outcome)
	if err != .None do return {}, err
	return command_output_line(command.verb, outcome, completion)
}

@(private = "file")
command_output_completion :: proc(
	command: Image_Command, outcome: Image_Command_Outcome,
) -> (Image_Command_Completion, dd.Error) {
	if outcome.status < .Complete || outcome.status > .Unknown || outcome.phase >= .Received ||
	   outcome.last > .Durable_Reopen || outcome.publication > .Recovery_Required ||
	   outcome.primary < .None || outcome.primary > .Timeout ||
	   outcome.cleanup < .None || outcome.cleanup > .Timeout {
		return .Incomplete, .Invalid
	}

	o := outcome.observations
	if (o.build.generation == {}) != (o.build.digest == {}) ||
	   (o.bundle.generation == {}) != (o.bundle.digest == {}) {
		return .Incomplete, .Invalid
	}
	if (o.request != {} && o.request != command.request) ||
	   (command.verb == .Produce &&
	    ((o.build != {} && o.build != command.build) || (o.bundle != {} && o.bundle != command.bundle))) ||
	   (command.verb != .Produce && o.manifest != {} && o.manifest != command.manifest) {
		return .Incomplete, .Pin
	}

	if outcome.status != .Complete {
		recovery := outcome.phase == .Recovery || outcome.last >= .Move ||
			outcome.primary == .Recovery_Required || outcome.cleanup == .Recovery_Required
		if (outcome.primary == .None && outcome.cleanup == .None) ||
		   outcome.publication == .Candidate || outcome.publication == .Moved_Pending ||
		   (recovery && outcome.publication != .Recovery_Required) {
			return .Incomplete, .Invalid
		}
		return .Incomplete, .None
	}

	if outcome.primary != .None || outcome.cleanup != .None || outcome.phase != .Active ||
	   o.attempt == {} || o.request == {} || o.build == {} || o.bundle == {} ||
	   o.manifest == {} || o.image == {} {
		return .Incomplete, .Invalid
	}
	#partial switch command.verb {
	case .Produce:
		if outcome.last == .Candidate_Close && outcome.publication == .Candidate do return .Candidate_Closed, .None
	case .Verify:
		if outcome.last == .Candidate_Reopen && outcome.publication == .None do return .Observations_Complete, .None
	case .Handoff:
		if outcome.last == .Durable_Reopen && outcome.publication == .Moved_Pending do return .Handoff_Complete, .None
	}
	return .Incomplete, .Invalid
}

@(private = "file")
command_output_line :: proc(
	verb: Image_Command_Verb, outcome: Image_Command_Outcome, completion: Image_Command_Completion,
) -> (Image_Command_Output, dd.Error) {
	verbs := #partial [Image_Command_Verb]string{.Produce = "produce", .Verify = "verify", .Handoff = "handoff"}
	statuses := #partial [Image_Command_Status]string{
		.Complete = "Complete", .Refused = "Refused", .Failed = "Failed", .Unknown = "Unknown",
	}
	phases := #partial [Phase]string{
		.Invalid = "Invalid", .Idle = "Idle", .Active = "Active",
		.Failed = "Failed", .Refused = "Refused", .Recovery = "Recovery",
	}
	errors := [dd.Error]string{
		.None = "None", .Invalid = "Invalid", .Bounds = "Bounds", .Allocation = "Allocation",
		.Version = "Version", .Metadata = "Metadata", .Icon = "Icon", .Image = "Image",
		.Record = "Record", .Pin = "Pin", .Membership = "Membership", .Identity = "Identity",
		.Stale = "Stale", .Busy = "Busy", .Authority = "Authority",
		.Recovery_Required = "Recovery_Required", .Unsupported = "Unsupported",
		.IO = "IO", .Cancelled = "Cancelled", .Timeout = "Timeout",
	}
	publications := [Image_Command_Publication]string{
		.None = "none", .Candidate = "candidate", .Moved_Pending = "moved_pending",
		.Recovery_Required = "recovery_required",
	}
	completions := #partial [Image_Command_Completion]string{
		.Incomplete = "Incomplete", .Candidate_Closed = "Candidate_Closed",
		.Observations_Complete = "Observations_Complete", .Handoff_Complete = "Handoff_Complete",
	}
	keys :: [?]string{
		"verb", "status", "phase", "attempt", "primary", "cleanup", "publication", "completion",
		"request", "build", "bundle", "manifest", "image",
	}

	o := outcome.observations
	attempt: [32]u8
	request, manifest, image: [64]u8
	build, bundle: [97]u8
	values := [len(keys)]string{
		verbs[verb], statuses[outcome.status], phases[outcome.phase],
		command_output_hex(attempt[:], o.attempt[:]),
		errors[outcome.primary], errors[outcome.cleanup], publications[outcome.publication], completions[completion],
		command_output_hex(request[:], o.request[:]),
		command_output_pin(&build, o.build.generation, o.build.digest),
		command_output_pin(&bundle, o.bundle.generation, o.bundle.digest),
		command_output_hex(manifest[:], o.manifest[:]), command_output_hex(image[:], o.image[:]),
	}

	// All values are fixed ASCII words or lowercase hex with an optional pin
	// separator. Account for separators, quotes, braces and the final LF.
	size := 2
	for key, i in keys do size += len(key) + len(values[i]) + 6
	if size > IMAGE_COMMAND_OUTPUT_MAX_BYTES do return {}, .Bounds

	out := Image_Command_Output{completion = completion}
	for key, i in keys {
		prefix := "{\"" if i == 0 else ",\""
		out.size += copy(out.bytes[out.size:], prefix)
		out.size += copy(out.bytes[out.size:], key)
		out.size += copy(out.bytes[out.size:], "\":\"")
		out.size += copy(out.bytes[out.size:], values[i])
		out.size += copy(out.bytes[out.size:], "\"")
	}
	out.size += copy(out.bytes[out.size:], "}\n")
	return out, .None
}

@(private = "file")
command_output_hex :: proc(dest, bytes: []u8) -> string {
	alphabet := "0123456789abcdef"
	nonzero := false
	for b, i in bytes {
		dest[2*i], dest[2*i+1] = alphabet[b >> 4], alphabet[b & 15]
		nonzero = nonzero || b != 0
	}
	return string(dest) if nonzero else ""
}

@(private = "file")
command_output_pin :: proc(dest: ^[97]u8, generation: dd.ID, digest: dd.Digest) -> string {
	id, hash := generation, digest
	if id == {} do return ""
	_ = command_output_hex(dest[:32], id[:])
	dest[32] = ':'
	_ = command_output_hex(dest[33:], hash[:])
	return string(dest[:])
}
