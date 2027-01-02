#+test
package desktopimage

import "core:testing"

// Independent fixture effects for generation A, with app submission ID A.
// B changes generation and byte classes independently of the app ticket ID.
A_CALLBACKS :: [Effect]Outcome {
	.None = {},
	.Produce_Grant = {.Clean, .A, .Approved_Effects, false},
	.Build_Argv = {.Clean, .A, .Reviewed_Build, false},
	.Darwin_Stage = {.Clean, .A, .Stage_Bytes, false},
	.Creation_Pins = {.Clean, .A, .Sealed_Pins, false},
	.Source_Custody = {.Clean, .A, .Held_Custody, false},
	.Explicit_Keychain = {.Clean, .A, .Pinned_Keychain, false},
	.Source_Recheck = {.Clean, .A, .Stage_Bytes, false},
	.Private_Copy = {.Clean, .A, .Stage_Bytes, false},
	.Sign_Storage = {.Clean, .Good, .Absent, true},
	.Sign_Cli = {.Clean, .Good, .Absent, true},
	.Sign_Main = {.Clean, .Good, .Absent, true},
	.Sign_Outer = {.Clean, .Good, .Absent, true},
	.Verify_Storage = {.Clean, .Good, .Absent, false},
	.Verify_Cli = {.Clean, .Good, .Absent, false},
	.Verify_Main = {.Clean, .Good, .Absent, false},
	.Verify_Outer = {.Clean, .Good, .Absent, false},
	.App_Zip = {.Clean, .Archived_Zip, .Signed_App, false},
	.App_Accept = {.Clean, .A, .Archived_Zip, true},
	.App_Staple = {.Clean, .Stapled_App, .Signed_App, false},
	.App_Ticket = {.Clean, .Stapled_App, .Absent, false},
	.App_Recheck = {.Clean, .Stapled_App, .Absent, false},
	.App_Assess = {.Clean, .Stapled_App, .Absent, false},
	.Freeze_App = {.Clean, .Frozen_App_A, .Stapled_App, false},
	.Create_Dmg = {.Clean, .Good, .Absent, false},
	.Sign_Dmg = {.Clean, .Good, .Absent, true},
	.Verify_Dmg_Signature = {.Clean, .Signed_Image, .Absent, false},
	.Dmg_Accept = {.Clean, .B, .Signed_Image, true},
	.Dmg_Staple = {.Clean, .Stapled_Image_A, .Signed_Image, false},
	.Dmg_Ticket = {.Clean, .Stapled_Image_A, .Absent, false},
	.Dmg_Recheck = {.Clean, .Stapled_Image_A, .Absent, false},
	.Dmg_Assess = {.Clean, .Stapled_Image_A, .Absent, false},
	.Verify_Image = {.Clean, .Stapled_Image_A, .Absent, false},
	.Attach_Production = {.Clean, .Stapled_Image_A, .Good, false},
	.Observe_Production = {.Clean, .Frozen_App_A, .Stapled_Image_A, false},
	.Detach_Production = {.Clean, .Good, .Absent, false},
	.Measure_Final = {.Clean, .Stapled_Image_A, .Absent, false},
	.Checksum = {.Clean, .Stapled_Image_A, .A, false},
	.Manifest = {.Clean, .Stapled_Image_A, .A, false},
	.Candidate_Close = {.Clean, .Good, .Absent, false},
	.Verify_Grant = {.Clean, .A, .Stapled_Image_A, false},
	.Candidate_Records = {.Clean, .A, .Stapled_Image_A, false},
	.Candidate_Image = {.Clean, .Stapled_Image_A, .Absent, false},
	.Attach_Candidate = {.Clean, .Stapled_Image_A, .Good, false},
	.Observe_Candidate = {.Clean, .Frozen_App_A, .Stapled_Image_A, false},
	.Detach_Candidate = {.Clean, .Good, .Absent, false},
	.Candidate_Reopen = {.Clean, .Stapled_Image_A, .A, false},
	.Review_Approval = {.Clean, .A, .Destination_Binding, false},
	.Handoff_Grant = {.Clean, .A, .Destination_Binding, false},
	.Copy_Records = {.Clean, .A, .Stapled_Image_A, false},
	.Copy_Image = {.Clean, .Stapled_Image_A, .Absent, false},
	.Attach_Copy = {.Clean, .Stapled_Image_A, .Good, false},
	.Observe_Copy = {.Clean, .Frozen_App_A, .Stapled_Image_A, false},
	.Detach_Copy = {.Clean, .Good, .Absent, false},
	.Copy_Reopen = {.Clean, .Stapled_Image_A, .A, false},
	.Cask = {.Clean, .Stapled_Image_A, .A, false},
	.Seal_Set = {.Clean, .Stapled_Image_A, .A, false},
	.Move = {.Clean, .Absent, .Destination_Binding, false},
	.Parent_Sync = {.Clean, .Stapled_Image_A, .Absent, false},
	.Durable_Reopen = {.Clean, .Stapled_Image_A, .A, false},
	.Child_Exit = {.Clean, .Good, .Absent, false},
	.Launcher_Reinspect = {.Clean, .Stapled_Image_A, .A, false},
	.Receipt = {.Clean, .A, .Stapled_Image_A, false},
}

callback :: proc(e: Effect, attempt: Attempt = .A, app_id: Submission_ID = .A) -> Outcome {
	callbacks := A_CALLBACKS
	o := callbacks[e]
	if attempt == .B {
		#partial switch o.observed {
		case .A: o.observed = .B
		case .Frozen_App_A: o.observed = .Frozen_App_B
		case .Stapled_Image_A: o.observed = .Stapled_Image_B
		}
		#partial switch o.binding {
		case .A: o.binding = .B
		case .Stapled_Image_A: o.binding = .Stapled_Image_B
		}
	}
	if e == .App_Accept do o.observed = Evidence(app_id)
	if e == .Dmg_Accept do o.observed = .B if app_id == .A else .A
	return o
}

prefix :: proc(t: ^testing.T, end: Effect, attempt: Attempt = .A, app_id: Submission_ID = .A) -> Machine {
	m := init()
	testing.expect(t, step(&m, .Begin, {{attempt = attempt}, {}}))
	for number in 1 ..= int(end) {
		e := Effect(number)
		r, has_request := request(m)
		if !testing.expectf(t, has_request && r == {attempt, e}, "issued request for %v", e) do break
		outcome := callback(e, attempt, app_id)
		testing.expect(t, complete(&m, r, outcome))
		row := snapshot(m)
		if !testing.expectf(t, row.op == .Complete && row.input == {r, outcome} &&
			row.reply == .Accepted && row.s.progress.count == u8(e) && row.s.progress.last == e,
			"completed row for %v: %v", e, row) {
			break
		}
	}
	return m
}
