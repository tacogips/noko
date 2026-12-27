package webcli

import client "../serviceclient"

@(private)
CLIENT_DIRECT :: "--endpoint U --instance I --generation G --ref R --run-id N"
@(private)
CLIENT_PREFIX :: "noko serve client "
@(private)
CLIENT_PROFILE :: " --profile-dir P"
@(private)
CLIENT_SYNTAX :: [client.Verb]string{
	.Enroll = CLIENT_PREFIX + "enroll" + CLIENT_PROFILE + " " + CLIENT_DIRECT + " --pid PID --auth-origin A --auth-pid APID --user USER",
	.Save = CLIENT_PREFIX + "save" + CLIENT_PROFILE + " NAME " + CLIENT_DIRECT,
	.List = CLIENT_PREFIX + "list" + CLIENT_PROFILE,
	.Show = CLIENT_PREFIX + "show" + CLIENT_PROFILE + " NAME",
	.Use = CLIENT_PREFIX + "use" + CLIENT_PROFILE + " NAME",
	.Remove = CLIENT_PREFIX + "remove" + CLIENT_PROFILE + " NAME",
	.Status = CLIENT_PREFIX + "status" + CLIENT_PROFILE + " (" + CLIENT_DIRECT + " | --remote NAME | --selected)",
}
@(private)
CLIENT_HELP :: [client.Verb]string{
	.Enroll = "Collect one approved device pair from private stdin and approve one managed session.status binding. Supply both listener PIDs from trusted launches. Endpoints must be on separate literal IPv4 loopback ports. Deliver the service key to credentials/R before enrolling. Each network exchange is limited to five seconds.\n",
	.Save = "Give an enrolled, unnamed binding a unique name in the explicit private profile.\n",
	.List = "List saved names and public binding information in the explicit private profile.\n",
	.Show = "Show public binding information for one saved name in the explicit private profile.\n",
	.Use = "Set the selected saved name in the explicit private profile.\n",
	.Remove = "Remove a saved name and its binding from the explicit private profile. Server grants are managed separately.\n",
	.Status = "Read the fixed managed session status through a direct, named or selected loopback binding. Both pinned processes must still authorize the read and the profile view must remain current. Each exchange is limited to five seconds.\n",
}

@(private)
client_help :: proc(syntax, help: string) -> int {
	if !write_all(1, "usage: ") || !write_all(1, syntax) ||
	   !write_all(1, "\n\n") || !write_all(1, help) {return report("writing the result failed", 1)}
	return 0
}

@(private)
client_main :: proc(args: []string) -> int {
	if len(args) == 1 && (args[0] == "-h" || args[0] == "--help") {
		return client_help("noko serve client <enroll|save|list|show|use|remove|status> --profile-dir P ...",
			"Use an explicit owner-private profile for an authorized managed loopback service read. Run a verb with --help for its exact form.\n")
	}
	if len(args) == 0 {return report("invalid client arguments", 2)}
	verb: client.Verb
	switch args[0] {
	case "enroll": verb = .Enroll
	case "save": verb = .Save
	case "list": verb = .List
	case "show": verb = .Show
	case "use": verb = .Use
	case "remove": verb = .Remove
	case "status": verb = .Status
	case: return report("invalid client arguments", 2)
	}
	if len(args) == 2 && (args[1] == "-h" || args[1] == "--help") {
		syntax, help := CLIENT_SYNTAX, CLIENT_HELP
		return client_help(syntax[verb], help[verb])
	}
	request, parse_err := client.parse(verb, args[1:])
	if parse_err == .Malformed_Reference {return report("malformed credential reference", 2)}
	if parse_err != .None {return report("invalid client arguments", 2)}
	switch client.execute(request) {
	case .None: return 0
	case .Missing_Credential: return report("missing credential", 1)
	case .Unenrolled: return report("unenrolled service binding", 1)
	case .Stale: return report("stale service selection", 1)
	case .Missing_Name: return report("missing saved service name", 1)
	case .No_Selection: return report("no saved service selected", 1)
	case .Denied: return report("service read denied", 1)
	case .Unsafe: return report("unsafe client profile state", 1)
	case .Unavailable: return report("service transport unavailable", 1)
	case .Conflict: return report("client profile conflict", 1)
	case .Output: return report("writing the result failed", 1)
	case .Invalid, .Usage, .Malformed_Reference: return report("invalid client arguments", 2)
	}
	return 1
}
