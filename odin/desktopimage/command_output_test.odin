#+test

package desktopimage

import dd "../desktopdelivery"
import "core:testing"

@(private = "file")
OUTPUT_BUILD :: "ab000000000000000000000000000001:1200000000000000000000000000000000000000000000000000000000000003"
@(private = "file")
OUTPUT_BUNDLE :: "cd000000000000000000000000000004:4500000000000000000000000000000000000000000000000000000000000006"
@(private = "file")
OUTPUT_REQUEST :: "7800000000000000000000000000000000000000000000000000000000000009"
@(private = "file")
OUTPUT_MANIFEST :: "9a000000000000000000000000000000" + "0000000000000000000000000000000b"

#assert(len(OUTPUT_MANIFEST) == 64)

@(private = "file")
output_command :: proc(verb: string) -> (Image_Command, bool) {
	switch verb {
	case "--help": return parse_image_command({"--help"})
	case "produce": return parse_image_command({verb, "--build", OUTPUT_BUILD, "--bundle", OUTPUT_BUNDLE, "--request", OUTPUT_REQUEST})
	case: return parse_image_command({verb, "--manifest", OUTPUT_MANIFEST, "--request", OUTPUT_REQUEST})
	}
}

// Construct observation bytes independently of parsed argv.
@(private = "file")
output_observations :: proc() -> Image_Command_Observations {
	return {
		attempt = {0 = 0xef, 15 = 0x10},
		request = {0 = 0x78, 31 = 0x09},
		build = {{0 = 0xab, 15 = 1}, {0 = 0x12, 31 = 3}},
		bundle = {{0 = 0xcd, 15 = 4}, {0 = 0x45, 31 = 6}},
		manifest = {0 = 0x9a, 31 = 0x0b},
		image = {0 = 0xfe, 31 = 0x01},
	}
}

@(private = "file")
OUTPUT_GOLDEN_PINS :: "\"request\":\"7800000000000000000000000000000000000000000000000000000000000009\"," +
	"\"build\":\"ab000000000000000000000000000001:1200000000000000000000000000000000000000000000000000000000000003\"," +
	"\"bundle\":\"cd000000000000000000000000000004:4500000000000000000000000000000000000000000000000000000000000006\"," +
	"\"manifest\":\"9a0000000000000000000000000000000000000000000000000000000000000b\"," +
	"\"image\":\"fe00000000000000000000000000000000000000000000000000000000000001\"}\n"

@(test)
image_command_output_complete_goldens :: proc(t: ^testing.T) {
	cases := [?]struct {
		verb: string,
		last: Effect,
		publication: Image_Command_Publication,
		completion: Image_Command_Completion,
		golden: string,
	}{
		{"produce", .Candidate_Close, .Candidate, .Candidate_Closed,
		 "{\"verb\":\"produce\",\"status\":\"Complete\",\"phase\":\"Active\",\"attempt\":\"ef000000000000000000000000000010\"," +
		 "\"primary\":\"None\",\"cleanup\":\"None\",\"publication\":\"candidate\",\"completion\":\"Candidate_Closed\"," + OUTPUT_GOLDEN_PINS},
		{"verify", .Candidate_Reopen, .None, .Observations_Complete,
		 "{\"verb\":\"verify\",\"status\":\"Complete\",\"phase\":\"Active\",\"attempt\":\"ef000000000000000000000000000010\"," +
		 "\"primary\":\"None\",\"cleanup\":\"None\",\"publication\":\"none\",\"completion\":\"Observations_Complete\"," + OUTPUT_GOLDEN_PINS},
		{"handoff", .Durable_Reopen, .Moved_Pending, .Handoff_Complete,
		 "{\"verb\":\"handoff\",\"status\":\"Complete\",\"phase\":\"Active\",\"attempt\":\"ef000000000000000000000000000010\"," +
		 "\"primary\":\"None\",\"cleanup\":\"None\",\"publication\":\"moved_pending\",\"completion\":\"Handoff_Complete\"," + OUTPUT_GOLDEN_PINS},
	}
	for item in cases {
		command, ok := output_command(item.verb)
		if !testing.expectf(t, ok, "valid %s fixture must parse", item.verb) do continue
		decision := decide_image_command(command, false)
		out, err := project_image_command_output(command, decision, {
			status = .Complete, phase = .Active, last = item.last, publication = item.publication,
			observations = output_observations(),
		})
		testing.expect_value(t, err, dd.Error.None)
		testing.expect_value(t, out.size, len(item.golden))
		testing.expect(t, out.size <= 4096)
		testing.expect_value(t, string(out.bytes[:out.size]), item.golden)
		testing.expect_value(t, out.completion, item.completion)
		testing.expect_value(t, int(image_command_exit_status(command, decision, out.completion, .None, .None, .None)), 0)
	}
}

@(test)
image_command_output_denial_help_and_presence :: proc(t: ^testing.T) {
	help_golden :: "Usage: noko-desktop-image --help\n" +
		"       noko-desktop-image produce --build PIN --bundle PIN --request SHA256\n" +
		"       noko-desktop-image verify --manifest SHA256 --request SHA256\n" +
		"       noko-desktop-image handoff --manifest SHA256 --request SHA256\n"
	denial_suffix :: "\",\"status\":\"Refused\",\"phase\":\"Invalid\",\"attempt\":\"\",\"primary\":\"Authority\"," +
		"\"cleanup\":\"None\",\"publication\":\"none\",\"completion\":\"Incomplete\",\"request\":\"\"," +
		"\"build\":\"\",\"bundle\":\"\",\"manifest\":\"\",\"image\":\"\"}\n"
	testing.expect_value(t, IMAGE_COMMAND_DRY_RUN_ENV, "NOKO_PACKAGING_DRY_RUN")
	verbs := [?]string{"--help", "produce", "verify", "handoff"}
	settings := [?]Maybe(string){nil, "", "0", "1", "arbitrary"}
	for verb in verbs {
		command, ok := output_command(verb)
		if !testing.expectf(t, ok, "valid %s fixture must parse", verb) do continue
		for setting in settings {
			_, present := setting.?
			decision := decide_image_command(command, present)
			if !present && verb != "--help" {
				testing.expect_value(t, decision, Image_Command_Decision.Read_Authority)
				continue
			}
			out, err := project_image_command_output(command, decision)
			testing.expect_value(t, err, dd.Error.None)
			testing.expect_value(t, out.completion, Image_Command_Completion.Incomplete)
			if verb == "--help" {
				expected := "" if present else help_golden
				testing.expect_value(t, string(out.bytes[:out.size]), expected)
				expected_exit := 1 if present else 0
				testing.expect_value(t, int(image_command_exit_status(command, decision, .Help_Written, .None, .None, .None)), expected_exit)
			} else {
				expected: string
				switch verb {
				case "produce": expected = "{\"verb\":\"produce" + denial_suffix
				case "verify": expected = "{\"verb\":\"verify" + denial_suffix
				case "handoff": expected = "{\"verb\":\"handoff" + denial_suffix
				}
				testing.expect_value(t, string(out.bytes[:out.size]), expected)
			}
		}
	}
}

@(test)
image_command_output_preserves_partial_recovery_and_missing_evidence :: proc(t: ^testing.T) {
	command, ok := output_command("handoff")
	if !testing.expect(t, ok) do return
	decision := decide_image_command(command, false)
	partial := Image_Command_Outcome{
		status = .Unknown, phase = .Recovery, last = .Move, primary = .Timeout, cleanup = .IO,
		publication = .Recovery_Required,
		observations = {attempt = {0 = 1}, image = {31 = 0xaf}},
	}
	out, err := project_image_command_output(command, decision, partial)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, out.completion, Image_Command_Completion.Incomplete)
	testing.expect_value(t, string(out.bytes[:out.size]),
		"{\"verb\":\"handoff\",\"status\":\"Unknown\",\"phase\":\"Recovery\",\"attempt\":\"01000000000000000000000000000000\"," +
		"\"primary\":\"Timeout\",\"cleanup\":\"IO\",\"publication\":\"recovery_required\",\"completion\":\"Incomplete\"," +
		"\"request\":\"\",\"build\":\"\",\"bundle\":\"\",\"manifest\":\"\"," +
		"\"image\":\"00000000000000000000000000000000000000000000000000000000000000af\"}\n")

	out, err = project_image_command_output(command, decision, {status = .Refused, primary = .Authority})
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, string(out.bytes[:out.size]),
		"{\"verb\":\"handoff\",\"status\":\"Refused\",\"phase\":\"Invalid\",\"attempt\":\"\",\"primary\":\"Authority\"," +
		"\"cleanup\":\"None\",\"publication\":\"none\",\"completion\":\"Incomplete\",\"request\":\"\"," +
		"\"build\":\"\",\"bundle\":\"\",\"manifest\":\"\",\"image\":\"\"}\n")
	out, err = project_image_command_output(command, decision)
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect_value(t, out, Image_Command_Output{})

	late := Image_Command_Outcome{
		status = .Failed, phase = .Active, last = .Durable_Reopen, cleanup = .IO,
	}
	out, err = project_image_command_output(command, decision, late)
	testing.expect(t, err == .Invalid && out == (Image_Command_Output{}))
	late.publication = .Recovery_Required
	out, err = project_image_command_output(command, decision, late)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, string(out.bytes[:out.size]),
		"{\"verb\":\"handoff\",\"status\":\"Failed\",\"phase\":\"Active\",\"attempt\":\"\",\"primary\":\"None\"," +
		"\"cleanup\":\"IO\",\"publication\":\"recovery_required\",\"completion\":\"Incomplete\",\"request\":\"\"," +
		"\"build\":\"\",\"bundle\":\"\",\"manifest\":\"\",\"image\":\"\"}\n")
}

@(test)
image_command_output_rejects_malformed_projections :: proc(t: ^testing.T) {
	command, ok := output_command("produce")
	if !testing.expect(t, ok) do return
	decision := decide_image_command(command, false)
	Fault :: enum {
		Status, Phase, Effect, Publication, Primary, Cleanup,
		Attempt_Missing, Request_Missing, Build_Missing, Bundle_Missing, Manifest_Missing, Image_Missing,
		Build_Generation, Build_Digest, Bundle_Generation, Bundle_Digest,
		Request_Conflict, Build_Conflict, Bundle_Conflict, Complete_With_Primary, Complete_With_Cleanup,
		Failure_No_Error, Failure_Claims_Candidate, Failure_Claims_Move, Recovery_With_No_Publication,
	}
	for fault in Fault {
		outcome := Image_Command_Outcome{
			status = .Complete, phase = .Active, last = .Candidate_Close,
			publication = .Candidate, observations = output_observations(),
		}
		expected := dd.Error.Invalid
		switch fault {
		case .Status: outcome.status = Image_Command_Status(255)
		case .Phase: outcome.phase = Phase(255)
		case .Effect: outcome.last = Effect(255)
		case .Publication: outcome.publication = Image_Command_Publication(255)
		case .Primary: outcome.primary = dd.Error(255)
		case .Cleanup: outcome.cleanup = dd.Error(-1)
		case .Attempt_Missing: outcome.observations.attempt = {}
		case .Request_Missing: outcome.observations.request = {}
		case .Build_Missing: outcome.observations.build = {}
		case .Bundle_Missing: outcome.observations.bundle = {}
		case .Manifest_Missing: outcome.observations.manifest = {}
		case .Image_Missing: outcome.observations.image = {}
		case .Build_Generation: outcome.observations.build.generation = {}
		case .Build_Digest: outcome.observations.build.digest = {}
		case .Bundle_Generation: outcome.observations.bundle.generation = {}
		case .Bundle_Digest: outcome.observations.bundle.digest = {}
		case .Request_Conflict: outcome.observations.request[1] = 1; expected = .Pin
		case .Build_Conflict: outcome.observations.build.digest[1] = 1; expected = .Pin
		case .Bundle_Conflict: outcome.observations.bundle.generation[1] = 1; expected = .Pin
		case .Complete_With_Primary: outcome.primary = .Timeout
		case .Complete_With_Cleanup: outcome.cleanup = .IO
		case .Failure_No_Error: outcome.status, outcome.publication = .Failed, .None
		case .Failure_Claims_Candidate: outcome.status, outcome.primary = .Failed, .Pin
		case .Failure_Claims_Move: outcome.status, outcome.primary, outcome.publication = .Failed, .Pin, .Moved_Pending
		case .Recovery_With_No_Publication:
			outcome.status, outcome.phase, outcome.primary, outcome.publication = .Unknown, .Recovery, .IO, .None
		}
		out, err := project_image_command_output(command, decision, outcome)
		testing.expectf(t, err == expected && out == (Image_Command_Output{}), "fault %v returned %v", fault, err)
	}

	handoff, valid := output_command("handoff")
	if !testing.expect(t, valid) do return
	out, err := project_image_command_output(handoff, decide_image_command(handoff, false), {
		status = .Failed, primary = .IO, observations = {manifest = {0 = 1}},
	})
	testing.expect_value(t, err, dd.Error.Pin)
	testing.expect_value(t, out, Image_Command_Output{})
}

@(test)
image_command_output_completion_and_exit_precedence :: proc(t: ^testing.T) {
	verbs := [?]string{"--help", "produce", "verify", "handoff"}
	completions := [?]Image_Command_Completion{.Help_Written, .Candidate_Closed, .Observations_Complete, .Handoff_Complete}
	effects := [?]Effect{.Candidate_Close, .Candidate_Reopen, .Durable_Reopen}
	publications := [?]Image_Command_Publication{.Candidate, .None, .Moved_Pending}
	for verb, i in verbs {
		command, ok := output_command(verb)
		if !testing.expectf(t, ok, "valid %s fixture must parse", verb) do continue
		actual := decide_image_command(command, false)
		for decision in Image_Command_Decision {
			for completion in Image_Command_Completion {
				for mask in 0..<8 {
					primary := dd.Error.Timeout if mask & 1 != 0 else .None
					cleanup := dd.Error.Cancelled if mask & 2 != 0 else .None
					output := dd.Error.IO if mask & 4 != 0 else .None
					expected := 1
					if decision == .Usage {
						expected = 2
					} else if decision == actual && completion == completions[i] && mask == 0 {
						expected = 0
					}
					exit := image_command_exit_status(command, decision, completion, primary, cleanup, output)
					testing.expectf(t, int(exit) == expected, "%s, %v, %v, mask %d: exit %d", verb, decision, completion, mask, exit)
				}
			}
		}
		if i == 0 do continue
		for effect in Effect {
			for publication in Image_Command_Publication {
				out, err := project_image_command_output(command, actual, {
					status = .Complete, phase = .Active, last = effect, publication = publication,
					observations = output_observations(),
				})
				if effect == effects[i-1] && publication == publications[i-1] {
					testing.expect(t, err == .None && out.completion == completions[i] && out.size > 0)
				} else {
					testing.expect(t, err == .Invalid && out == (Image_Command_Output{}))
				}
			}
		}
	}

	malformed := [?][]string{nil, {"--help", "verify"}, {"produce"}, {"verify", "--manifest", OUTPUT_MANIFEST}}
	for args in malformed {
		command, valid := parse_image_command(args)
		testing.expect(t, !valid)
		decision := decide_image_command(command, true)
		out, err := project_image_command_output(command, decision, {status = Image_Command_Status(255)})
		testing.expect(t, err == .None && out == (Image_Command_Output{}))
		testing.expect_value(t, int(image_command_exit_status(command, decision, .Candidate_Closed, .Pin, .IO, .IO)), 2)
	}
}

@(test)
image_command_output_bad_manifest_width_takes_usage_precedence :: proc(t: ^testing.T) {
	verbs := [?]string{"verify", "handoff"}
	manifests := [?]string{OUTPUT_MANIFEST[2:], "00" + OUTPUT_MANIFEST}
	dry_run_settings := [?]bool{false, true}
	for verb in verbs {
		for manifest in manifests {
			command, ok := parse_image_command({verb, "--manifest", manifest, "--request", OUTPUT_REQUEST})
			testing.expectf(t, !ok, "%s accepted a %d-character manifest digest", verb, len(manifest))
			for dry_run_present in dry_run_settings {
				decision := decide_image_command(command, dry_run_present)
				testing.expect_value(t, decision, Image_Command_Decision.Usage)
				out, err := project_image_command_output(command, decision, {
					status = .Unknown, phase = .Recovery, last = .Move,
					primary = .Timeout, cleanup = .IO, publication = .Recovery_Required,
				})
				testing.expect_value(t, err, dd.Error.None)
				testing.expect_value(t, out, Image_Command_Output{})
				exit := image_command_exit_status(command, decision, out.completion, .Timeout, .IO, .IO)
				testing.expect_value(t, exit, Image_Command_Exit.Usage)
			}
		}
	}
}
