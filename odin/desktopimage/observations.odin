package desktopimage

@(private)
frozen_app :: proc(attempt: Attempt) -> Evidence {
	return .Frozen_App_A if attempt == .A else .Frozen_App_B
}

@(private)
final_image :: proc(attempt: Attempt) -> Evidence {
	return .Stapled_Image_A if attempt == .A else .Stapled_Image_B
}

@(private)
is_attach :: proc(e: Effect) -> bool {
	return e == .Attach_Production || e == .Attach_Candidate || e == .Attach_Copy
}

@(private)
is_detach :: proc(e: Effect) -> bool {
	return e == .Detach_Production || e == .Detach_Candidate || e == .Detach_Copy
}

// The adapter must use its independently pinned explicit keychain for these
// invocations and attest the binding in the outcome.
requires_keychain :: proc(e: Effect) -> bool {
	return (e >= .Sign_Storage && e <= .Sign_Outer) ||
	       e == .App_Accept || e == .Sign_Dmg || e == .Dmg_Accept
}

@(private)
observation_matches :: proc(s: State, input: Input) -> bool {
	e := input.request.effect
	value, binding := input.outcome.observed, input.outcome.binding
	c, pub := s.content, s.publication
	attempt := Evidence(s.attempt)
	final := final_image(s.attempt)

	if requires_keychain(e) && !input.outcome.explicit_keychain do return false
	#partial switch e {
	case .Produce_Grant:
		return value == attempt && binding == .Approved_Effects
	case .Verify_Grant:
		return value == attempt && binding == c.manifest_revision
	case .Handoff_Grant:
		return value == attempt && value == Evidence(pub.approved_attempt) &&
		       binding == pub.approved_destination
	case .Build_Argv:
		return value == attempt && binding == .Reviewed_Build
	case .Creation_Pins:
		return value == attempt && binding == .Sealed_Pins
	case .Source_Custody:
		return value == attempt && binding == .Held_Custody
	case .Explicit_Keychain:
		return value == attempt && binding == .Pinned_Keychain
	case .Darwin_Stage, .Source_Recheck, .Private_Copy:
		return value == attempt && binding == .Stage_Bytes
	case .App_Zip:
		return value == .Archived_Zip && binding == .Signed_App && binding == c.app
	case .App_Accept:
		return (value == .A || value == .B) && binding == .Archived_Zip && binding == c.zip
	case .App_Staple:
		return s.app_result.id != .None && value == .Stapled_App &&
		       binding == .Signed_App && binding == c.app
	case .Freeze_App:
		return value == frozen_app(s.attempt) && binding == .Stapled_App && binding == c.app
	case .App_Ticket, .App_Recheck, .App_Assess:
		return value == .Stapled_App && value == c.app
	case .Verify_Dmg_Signature:
		return value == .Signed_Image && value == c.image
	case .Dmg_Accept:
		return (value == .A || value == .B) && binding == .Signed_Image &&
		       binding == c.image && value != Evidence(s.app_result.id)
	case .Dmg_Staple:
		return s.dmg_result.id != .None && value == final && binding == .Signed_Image &&
		       binding == c.image
	case .Candidate_Reopen, .Copy_Reopen:
		return value == final && value == c.image && binding == Evidence(c.manifest_attempt)
	case .Durable_Reopen, .Launcher_Reinspect:
		return value == final && value == c.image && value == c.cask_revision &&
		       binding == Evidence(pub.approved_attempt) && binding == Evidence(c.manifest_attempt)
	case .Dmg_Ticket, .Dmg_Recheck, .Dmg_Assess, .Verify_Image, .Candidate_Image,
	     .Copy_Image, .Parent_Sync, .Measure_Final:
		return value == final && value == c.image
	case .Attach_Production, .Attach_Candidate, .Attach_Copy:
		return value == final && value == c.image && binding == .Good &&
		       (s.mounted.status == .None || s.mounted.status == .Detached)
	case .Observe_Production, .Observe_Candidate, .Observe_Copy:
		return s.mounted.status == .Open && value == c.frozen &&
		       value == frozen_app(s.attempt) && binding == c.image
	case .Detach_Production, .Detach_Candidate, .Detach_Copy:
		return s.mounted.status == .Checked && value == .Good
	case .Checksum, .Manifest, .Cask, .Seal_Set:
		return value == c.measured && value == c.image && binding == attempt
	case .Candidate_Records, .Copy_Records:
		return value == Evidence(c.manifest_attempt) && binding == c.manifest_revision &&
		       binding == c.image
	case .Review_Approval:
		return value == Evidence(c.manifest_attempt) && (value == .A || value == .B) &&
		       binding == .Destination_Binding
	case .Move:
		return value == .Absent && binding == pub.approved_destination &&
		       pub.destination == .Absent && pub.approved_attempt == s.attempt
	case .Receipt:
		return value == attempt && binding == c.manifest_revision
	}
	return value == .Good
}
