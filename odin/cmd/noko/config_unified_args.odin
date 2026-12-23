package main

// Launch grammar of the unified configuration mount:
//
//   noko workflow serve --configuration --profiles --profile-dir ROOT --allow FIELD --once [GRANTS]
//
// Parsing is structural. It never touches stdin, the filesystem or the
// environment, and rejected input is never echoed.

import ca "../../configadmin"
import lc "../../localconfig"

CONFIG_UNIFIED_USAGE :: "usage: noko workflow serve --configuration --profiles --profile-dir ROOT --allow FIELD --once [GRANTS]\n"

CONFIG_UNIFIED_HELP :: `usage: noko workflow serve --configuration --profiles --profile-dir ROOT --allow FIELD --once [GRANTS]

Serve exactly one configuration request on 127.0.0.1 over GraphQL. ROOT is an
existing private (0700) directory with an initialized "default" profile. All
fields share one revision and one stored image. FIELD is one of

  configuration
  updateAppearanceConfiguration
  createProfileConfiguration
  switchProfileConfiguration
  removeProfileConfiguration
  updateAssistantConfiguration
  updateHTTPServerConfiguration
  addWorkflowDirectoryConfiguration    --directory DIR
  updateWorkflowStorageConfiguration   --storage DIR
  updateWorkflowInstanceConfiguration  --instance ID --workflow W --source-identity S [--workdir DIR]
  registerEventSourceConfiguration     --instance ID --workflow W --source-identity S

The first successful mutation adopts ROOT into the shared image. Older files
stay unchanged and are no longer read. stdin carries exactly 64 lowercase hex
characters and one LF, then EOF. The request sends it as
"Authorization: Bearer <secret>". Nothing is executed or scheduled.
`

Config_Unified_Field :: enum u8 {
	None,
	Read,
	Appearance,
	Create,
	Switch,
	Remove,
	Admin, // the six administrative mutations, told apart by grant.kind
}

Config_Unified_Options :: struct {
	root, allow: string, // borrowed from argv
	field:       Config_Unified_Field,
	grant:       ca.Grant,
}

config_unified_field :: proc(name: string) -> Config_Unified_Field {
	switch name {
	case "configuration": return .Read
	case "updateAppearanceConfiguration": return .Appearance
	case "createProfileConfiguration": return .Create
	case "switchProfileConfiguration": return .Switch
	case "removeProfileConfiguration": return .Remove
	}
	return .Admin if ca.kind_of(name) != .None else .None
}

// True for the unified form and for any mixed configuration selectors. The
// older ordered forms are left to their own handlers.
config_unified_selected :: proc(tail: []string) -> bool {
	configuration, profiles, other, misplaced := false, false, false, false
	for arg, i in tail {
		switch arg {
		case "--configuration":
			configuration = true
			if i > 0 {misplaced = true}
		case "--profiles": profiles = true
		case "--configuration-profiles", "--configuration-admin": other = true
		}
	}
	return configuration && (profiles || other || misplaced)
}

config_unified_parse :: proc(tail: []string) -> (opts: Config_Unified_Options, help: bool, ok: bool) {
	if len(tail) == 3 && tail[0] == "--configuration" && tail[1] == "--profiles" && tail[2] == "--help" {return {}, true, true}
	if len(tail) < 7 || tail[0] != "--configuration" || tail[1] != "--profiles" || tail[2] != "--profile-dir" || tail[4] != "--allow" || tail[6] != "--once" {
		return {}, false, false
	}
	opts.root, opts.allow = tail[3], tail[5]
	opts.field = config_unified_field(opts.allow)
	if opts.field == .None {return {}, false, false}
	if _, reason := lc.resolve(opts.root, lc.CATALOG_DEFAULT_PROFILE); reason != .None {return {}, false, false}
	rest := tail[7:]
	if opts.field != .Admin {
		if len(rest) != 0 {return {}, false, false}
		return opts, false, true
	}
	g := &opts.grant
	g.kind = ca.kind_of(opts.allow)
	switch g.kind {
	case .None: return {}, false, false
	case .Assistant, .Http:
		if len(rest) != 0 {return {}, false, false}
	case .Add_Directory:
		value, found := config_admin_operand(rest, 0, "--directory")
		if len(rest) != 2 || !found || !ca.valid_path(value) {return {}, false, false}
		g.directory = value
	case .Storage:
		value, found := config_admin_operand(rest, 0, "--storage")
		if len(rest) != 2 || !found || !ca.valid_path(value) {return {}, false, false}
		g.storage = value
	case .Instance, .Event:
		identity, has_identity := config_admin_operand(rest, 0, "--instance")
		workflow, has_workflow := config_admin_operand(rest, 2, "--workflow")
		source, has_source := config_admin_operand(rest, 4, "--source-identity")
		if !has_identity || !has_workflow || !has_source {return {}, false, false}
		if !ca.valid_id(identity) || !ca.valid_id(workflow) || !ca.valid_id(source) {return {}, false, false}
		g.identity, g.workflow, g.source_identity = identity, workflow, source
		if len(rest) == 8 && g.kind == .Instance {
			workdir, has_workdir := config_admin_operand(rest, 6, "--workdir")
			if !has_workdir || !ca.valid_path(workdir) {return {}, false, false}
			g.workdir = workdir
		} else if len(rest) != 6 {
			return {}, false, false
		}
	}
	return opts, false, true
}
