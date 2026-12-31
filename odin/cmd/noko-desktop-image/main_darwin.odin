package main

import "core:os"
import "core:sys/posix"
import dd "../../desktopdelivery"
import di "../../desktopimage"

main :: proc() {
	argv := os.args
	if len(argv) != 0 do argv = argv[1:]
	os.exit(int(run_image_command(argv)))
}

@(private)
run_image_command :: proc(args: []string) -> di.Image_Command_Exit {
	command, valid := di.parse_image_command(args)
	if !valid {
		return di.image_command_exit_status(command, .Usage, .Incomplete, .None, .None, .None)
	}

	decision := di.decide_image_command(command, posix.getenv(di.IMAGE_COMMAND_DRY_RUN_ENV) != nil)
	outcome: di.Image_Command_Outcome
	primary: dd.Error
	switch decision {
	case .Read_Authority:
		// Admission requires an independently authenticated, pinned host.
		// No inherited descriptor can establish that authority.
		primary = .Authority
		outcome = {status = .Refused, primary = primary}
	case .Denied:
		primary = .Authority
	case .Help, .Usage, .Invalid:
	}

	output, err := di.project_image_command_output(command, decision, outcome)
	return finish_image_output(command, decision, &output, primary, err, stdout_write, posix.close)
}
