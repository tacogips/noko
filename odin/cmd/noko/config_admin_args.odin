package main

// Launch grammar of `noko workflow serve --configuration-admin`. Parsing is
// structural. It never touches stdin, the filesystem or the environment, and
// rejected input is never echoed.

import ca "../../configadmin"
import lc "../../localconfig"

CONFIG_ADMIN_USAGE :: "usage: noko workflow serve --configuration-admin NAME --root ROOT --once --allow FIELD [GRANTS]\n"

CONFIG_ADMIN_HELP :: `usage: noko workflow serve --configuration-admin NAME --root ROOT --once --allow FIELD [GRANTS]

Serve exactly one administrative configuration mutation on 127.0.0.1 over
GraphQL for the existing private profile ROOT/NAME. FIELD and its grants are

  updateAssistantConfiguration
  updateHTTPServerConfiguration
  addWorkflowDirectoryConfiguration    --directory DIR
  updateWorkflowStorageConfiguration   --storage DIR
  updateWorkflowInstanceConfiguration  --instance ID --workflow W --source-identity S [--workdir DIR]
  registerEventSourceConfiguration     --instance ID --workflow W --source-identity S

DIR is an existing owner-only absolute directory. A storage reset targets
ROOT/NAME/.workflow-storage. Storage needs workflows and packages children.
stdin carries exactly 64 lowercase hex characters and one LF, then EOF. The
request sends it as "Authorization: Bearer <secret>". Nothing is executed,
dispatched or scheduled and no live listener is changed. Environment files,
environment variables and resolution, template mappings and gateway, matrix,
webhooky and file-change sources are not supported.
`

Config_Admin_Options :: struct {
	name, root: string, // borrowed from argv
	grant:      ca.Grant,
}

config_admin_operand :: proc(rest: []string, at: int, flag: string) -> (string, bool) {
	if at + 1 >= len(rest) || rest[at] != flag {return "", false}
	value := rest[at + 1]
	if len(value) == 0 || value[0] == '-' {return "", false}
	return value, true
}

// help is true only for `--configuration-admin --help`.
config_admin_parse :: proc(tail: []string) -> (opts: Config_Admin_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--configuration-admin" && tail[1] == "--help" {return {}, true, true}
	if len(tail) < 7 || tail[0] != "--configuration-admin" || tail[2] != "--root" || tail[4] != "--once" || tail[5] != "--allow" {
		return {}, false, false
	}
	opts.name, opts.root = tail[1], tail[3]
	if _, reason := lc.resolve(opts.root, opts.name); reason != .None {return {}, false, false}
	g := &opts.grant
	g.name = opts.name
	g.kind = ca.kind_of(tail[6])
	rest := tail[7:]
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
