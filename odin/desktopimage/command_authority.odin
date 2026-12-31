package desktopimage

import dd "../desktopdelivery"

// Comparison fields from the operation grant. The channel owner authenticates
// the grant and checks its scope, roots, lease, freshness and consumption.
Command_Grant_Binding :: struct {
	verb: Image_Command_Verb,
	attempt: dd.ID,
	request: Command_Request_Digest,
	manifest: Command_Manifest_Digest,
}

// Check authority inputs after Read_Authority. The channel owner supplies the
// immutable request and independently pinned host policy in authority and the
// admitted stage description or independently retained equivalent in stage.
// The result is only signing syntax. Native custody, tool binding, separate
// handoff approval, deadline checks and dispatch remain with the caller.
// authority and stage borrow for the call. Returned strings borrow signing_text.
validate_image_command_authority :: proc(
	command: Image_Command, decision: Image_Command_Decision, grant: Command_Grant_Binding,
	authority: ^Manifest_Authority, stage: ^dd.Bundle, signing_text: string,
) -> (dd.Signing_Intent, dd.Error) {
	if decision != .Read_Authority || !command_shape_valid(command) || command.verb == .Help ||
	   grant.verb != command.verb || authority == nil || authority.request.namespace != .Release ||
	   grant.attempt == {} || grant.attempt != authority.request.attempt {
		return {}, .Authority
	}
	r := &authority.request
	if grant.request != command.request || dd.Digest(command.request) != r.request ||
	   grant.manifest != command.manifest {
		return {}, .Pin
	}
	if command.verb == .Produce && (command.build != r.build || command.bundle != r.bundle) {
		return {}, .Pin
	}

	intent, syntax := dd.parse_signing_intent(signing_text)
	if syntax != .None do return {}, syntax
	if intent.mode != .Developer_ID_Plan || intent.domains != .None do return {}, .Authority
	if intent.bundle_id != dd.BUNDLE_ID || intent.team_id != authority.policy.team do return {}, .Identity
	if err := validate_manifest_authority(authority, stage); err != .None do return {}, err
	return intent, .None
}
