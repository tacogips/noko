package main

// Argument grammar for the local profile commands: version, config,
// environment and doctor. Parsing is purely structural and never touches the
// filesystem or the environment. Rejected input is never echoed.

Op :: enum u8 {
	None,
	Version,
	Path,
	Init,
	Show,
	Validate,
	Set,
	Status,
	Reload,
	Session,
	Doctor,
}

Local_Args :: struct {
	op:            Op,
	help:          bool,
	json:          bool,
	have_output:   bool,
	root, name:    string,
	have_root:     bool,
	have_name:     bool,
	effective:     bool,
	key, value:    string,
	positionals:   int,
	expected_text: string,
	have_expected: bool,
	id:            string,
}

op_name :: proc(op: Op) -> string {
	switch op {
	case .Version: return "version"
	case .Path: return "config.path"
	case .Init: return "config.init"
	case .Show: return "config.show"
	case .Validate: return "config.validate"
	case .Set: return "config.set"
	case .Status: return "environment.status"
	case .Reload: return "environment.reload"
	case .Session: return "environment.session"
	case .Doctor: return "doctor"
	case .None: return "noko"
	}
	return "noko"
}

is_help_flag :: proc(s: string) -> bool {
	return s == "--help" || s == "-h"
}

// group is the first word after noko; args is everything after it.
parse_local :: proc(group: string, args: []string) -> (a: Local_Args, ok: bool) {
	rest := args
	switch group {
	case "version":
		a.op = .Version
	case "doctor":
		a.op = .Doctor
	case "config":
		if len(args) == 0 {return}
		if is_help_flag(args[0]) {
			a.help = len(args) == 1
			return a, a.help
		}
		switch args[0] {
		case "path": a.op = .Path
		case "init": a.op = .Init
		case "show": a.op = .Show
		case "validate": a.op = .Validate
		case "set": a.op = .Set
		case: return
		}
		rest = args[1:]
	case "environment":
		if len(args) == 0 {return}
		if is_help_flag(args[0]) {
			a.help = len(args) == 1
			return a, a.help
		}
		switch args[0] {
		case "status": a.op = .Status
		case "reload": a.op = .Reload
		case "session": a.op = .Session
		case: return
		}
		rest = args[1:]
	case:
		return
	}
	if len(rest) == 1 && is_help_flag(rest[0]) {
		a.help = true
		return a, true
	}
	local := a.op != .Version
	i := 0
	for i < len(rest) {
		t := rest[i]
		switch t {
		case "--profile-dir":
			if !local || a.have_root || i + 1 >= len(rest) {return}
			a.root, a.have_root = rest[i + 1], true
			i += 2
		case "--profile":
			if !local || a.have_name || i + 1 >= len(rest) {return}
			a.name, a.have_name = rest[i + 1], true
			i += 2
		case "--output":
			if a.have_output || i + 1 >= len(rest) {return}
			switch rest[i + 1] {
			case "text": a.json = false
			case "json": a.json = true
			case: return
			}
			a.have_output = true
			i += 2
		case "--effective":
			if a.op != .Show || a.effective {return}
			a.effective = true
			i += 1
		case "--expected-revision":
			if a.op != .Set || a.have_expected || i + 1 >= len(rest) {return}
			a.expected_text, a.have_expected = rest[i + 1], true
			i += 2
		case:
			if len(t) > 0 && t[0] == '-' {return}
			switch a.op {
			case .Set:
				switch a.positionals {
				case 0: a.key = t
				case 1: a.value = t
				case: return
				}
				a.positionals += 1
			case .Session:
				if a.positionals > 0 {return}
				a.id = t
				a.positionals += 1
			case .None, .Version, .Path, .Init, .Show, .Validate, .Status, .Reload, .Doctor:
				return
			}
			i += 1
		}
	}
	// The pair is given whole or not at all, and only doctor may omit it here.
	// Flagless config never reaches this parser.
	if local && a.have_root != a.have_name {return}
	if local && !a.have_root && a.op != .Doctor {return}
	if a.op == .Set && (a.positionals != 2 || !a.have_expected) {return}
	if a.op == .Session && a.positionals != 1 {return}
	return a, true
}

HELP_CONFIG :: `usage: noko config SUBCOMMAND [--output FORMAT]
       noko config SUBCOMMAND --profile-dir ROOT --profile NAME [--output text|json]

Without profile flags the commands work on the default config.toml, found at
XDG_CONFIG_HOME/noko/config.toml, else HOME/.config/noko/config.toml.

default file subcommands:
  path [--output text|json]                 report the config.toml path
  show [--effective] [--output toml|json]   report the file or effective values
  init [--force] [--output text|json]       write a default 0600 config.toml
  validate [--output text|json]             check permissions and schema
  set KEY VALUE [--output text|json]        change one allowlisted dotted key

exit: 0 success, 1 invalid or refused, 2 usage

Local profile settings. ROOT is an existing private (0700) absolute directory
and NAME matches [a-z][a-z0-9_-]{0,31}; settings live in ROOT/NAME/settings.
With profile flags nothing is read from HOME, XDG, the working directory or the
environment.

profile subcommands:
  path                  report the settings path (does not open it)
  init                  create the private profile and revision 1 settings
  show [--effective]    report stored (or effective) settings
  validate              report presence, validity and reason separately
  set KEY VALUE --expected-revision R
                        change run_store or artifact_root if R is current

exit: 0 success, 1 invalid/missing/unready, 2 usage, 3 stale or existing
`

HELP_ENVIRONMENT :: `usage: noko environment SUBCOMMAND --profile-dir ROOT --profile NAME [--output text|json]

Local environment selection. This process only; no daemon is contacted and no
live service state is reported.

subcommands:
  status                report the admitted local settings revision
  reload                reread settings into this process (monotonic)
  session ID            read a confirmed session receipt from the admitted run store

live instance control:
usage: noko environment {status|reload} --instance ID [--profile NAME] [--output text|json]

Asks the running "noko serve --store ROOT --scope user|project" of the same
profile. Prints the identity, variable names and generation. Never values.

options:
  --instance ID           instance identity
  --profile NAME          serving profile (default "default")
  --output text|json      output form (default text)
  --server URL            not supported: there is no remote control
  --auth-token-file PATH  not supported: the file is never opened

exit: 0 success, 1 app_not_running or refused, 2 usage
`

HELP_DOCTOR :: `usage: noko doctor [--profile-dir ROOT --profile NAME] [--output text|json]

Offline readiness: profile admission, run store, artifact root and platform
prerequisites. Uses file metadata only; no program is executed.
The pair is optional: the default ROOT is HOME/.noko/nokoapp/profiles and NAME
is default. Nothing is created.

exit: 0 ready, 1 not ready, 2 usage
`

HELP_VERSION :: `usage: noko version [--output text|json]
`

help_text :: proc(group: string) -> string {
	switch group {
	case "config": return HELP_CONFIG
	case "environment": return HELP_ENVIRONMENT
	case "doctor": return HELP_DOCTOR
	}
	return HELP_VERSION
}
