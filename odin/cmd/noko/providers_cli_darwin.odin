package main

// `noko provider`: local provider metadata only. The command never starts a
// provider, contacts a network or reads a credential. Parsing is structural
// and rejected input is never echoed. The loopback GraphQL host shares the
// ordinary operations. Whole-row replacement belongs to the local CLI.

import "core:strings"
import "core:time"
import approot "../../approot"
import lc "../../localconfig"
import pdfcli "../../pdfcli"
import pv "../../providers"
import ps "../../providers/store"

PROVIDER_HELP :: `usage: noko provider VERB [--profile-dir ROOT --profile NAME] [--actor ACTOR]
  list [--output text|json]
  show ID [--output text|json]
  add --id ID --driver DRIVER [--custom-model MODEL]... [--api-key-env NAME] --expected-revision N
  update ID [--driver DRIVER] [--custom-model MODEL]... [--api-key-env NAME] --expected-revision N
  replace ID --driver DRIVER --expected-revision N [--custom-model MODEL]... [--api-key-env NAME]
  refresh [ID] --expected-revision N [--output text|json]
  remove ID --expected-revision N [--output text|json]
  serve --once --operation list|show|refresh|add|update|remove [--expected-revision N]

Local provider metadata of one initialized profile (see noko config init).
The profile pair is optional except for serve. Without it ROOT is
HOME/.noko/nokoapp/profiles and NAME is default, created by the first change,
which uses revision 0.
ACTOR selects a private namespace and defaults to local. Listing a model grants
nothing. NAME of --api-key-env is stored and never read.
replace rewrites an existing private registration and clears omitted fields,
including custom models, the environment reference and the label. If a write
reports uncertain_durability, reopen with list or show before deciding whether
to write again.
refresh records only what ROOT/NAME/provider-observations declares, one "ACTOR ID DRIVER STATE"
line each, where STATE is configured, unavailable or failed. An undeclared
entry is unknown.

exit: 0 success, 1 failure, 2 usage, 3 existing or stale
`

PROVIDER_DEFAULT_ACTOR :: "local"

Provider_Verb :: enum u8 {
	None,
	List,
	Show,
	Add,
	Update,
	Replace,
	Refresh,
	Remove,
	Serve,
}

Provider_Args :: struct {
	verb:          Provider_Verb,
	root, name:    string,
	actor:         string,
	json:          bool,
	once:          bool,
	operation:     pv.Op,
	has_operation: bool,
	id:            string,
	driver:        string,
	env:           string,
	expected:      string,
	seen:          bit_set[Provider_Flag],
	models:        [pv.MAX_CUSTOM]string,
	model_count:   int,
}

Provider_Flag :: enum u8 {
	Root,
	Name,
	Actor,
	Output,
	Expected,
	Id,
	Driver,
	Env,
	Operation,
	Once,
}

provider_operation :: proc(s: string) -> (pv.Op, bool) {
	switch s {
	case "list": return .List, true
	case "show": return .Show, true
	case "refresh": return .Refresh, true
	case "add": return .Add, true
	case "update": return .Update, true
	case "remove": return .Remove, true
	}
	return .List, false
}

// args is everything after `provider`. Model arguments are deduplicated here,
// in first-occurrence order.
provider_parse :: proc(args: []string) -> (a: Provider_Args, ok: bool) {
	if len(args) == 0 {return}
	switch args[0] {
	case "list": a.verb = .List
	case "show": a.verb = .Show
	case "add": a.verb = .Add
	case "update": a.verb = .Update
	case "replace": a.verb = .Replace
	case "refresh": a.verb = .Refresh
	case "remove": a.verb = .Remove
	case "serve": a.verb = .Serve
	case: return
	}
	a.actor = PROVIDER_DEFAULT_ACTOR
	positional := false
	for i := 1; i < len(args); i += 1 {
		t := args[i]
		flag: Provider_Flag
		switch t {
		case "--profile-dir": flag = .Root
		case "--profile": flag = .Name
		case "--actor": flag = .Actor
		case "--output": flag = .Output
		case "--expected-revision": flag = .Expected
		case "--id": flag = .Id
		case "--driver": flag = .Driver
		case "--api-key-env": flag = .Env
		case "--operation": flag = .Operation
		case "--once":
			if a.once || a.verb != .Serve {return}
			a.once = true
			a.seen += {.Once}
			continue
		case "--custom-model":
			if (a.verb != .Add && a.verb != .Update && a.verb != .Replace) || i + 1 >= len(args) {return}
			i += 1
			known := false
			for m in a.models[:a.model_count] {
				if m == args[i] {known = true}
			}
			if !known {
				if a.model_count >= pv.MAX_CUSTOM {return}
				a.models[a.model_count] = args[i]
				a.model_count += 1
			}
			continue
		case:
			if len(t) == 0 || t[0] == '-' || positional {return}
			#partial switch a.verb {
			case .Show, .Update, .Replace, .Refresh, .Remove:
				a.id, positional = t, true
				continue
			}
			return
		}
		if flag in a.seen || i + 1 >= len(args) {return}
		a.seen += {flag}
		i += 1
		value := args[i]
		#partial switch flag {
		case .Root: a.root = value
		case .Name: a.name = value
		case .Actor: a.actor = value
		case .Output:
			if a.verb == .Serve || a.verb == .Replace || (value != "text" && value != "json") {return}
			a.json = value == "json"
		case .Expected:
			if a.verb == .List || a.verb == .Show {return}
			a.expected = value
		case .Id:
			if a.verb != .Add {return}
			a.id = value
		case .Driver:
			if a.verb != .Add && a.verb != .Update && a.verb != .Replace {return}
			a.driver = value
		case .Env:
			if a.verb != .Add && a.verb != .Update && a.verb != .Replace {return}
			a.env = value
		case .Operation:
			if a.verb != .Serve {return}
			a.operation, a.has_operation = provider_operation(value)
			if !a.has_operation {return}
		}
	}
	// The pair defaults as a unit. The served form stays explicit.
	if (.Root in a.seen) != (.Name in a.seen) {return}
	if a.verb == .Serve && .Root not_in a.seen {return}
	switch a.verb {
	case .None: return
	case .List, .Refresh:
	case .Show, .Update, .Remove:
		if !positional {return}
	case .Replace:
		if !positional || .Driver not_in a.seen {return}
	case .Add:
		if .Id not_in a.seen || .Driver not_in a.seen {return}
	case .Serve:
		if !a.once || !a.has_operation {return}
		writes := pv.is_write(a.operation)
		if writes != (.Expected in a.seen) {return}
	}
	if a.verb != .Serve && a.verb != .List && a.verb != .Show && .Expected not_in a.seen {return}
	return a, true
}

// Operator-fixed scope of one command or one served request.
Provider_Scope :: struct {
	loc:      lc.Locator,
	actor:    string, // borrowed from argv
	grant:    pv.Grant,
	expected: u64,
	read_only: bool, // passive reads cannot trigger SQLite rollback recovery
}

// The one checked operation. out holds the snapshot read or committed and is
// empty on any failure.
provider_apply :: proc(scope: ^Provider_Scope, cmd: ^pv.Command, out: ^pv.Snapshot) -> pv.Reason {
	cmd.grant = scope.grant
	cmd.expected = scope.expected
	if scope.read_only && pv.is_write(cmd.op) {
		out^ = {}
		return .Forbidden
	}
	if !pv.is_write(cmd.op) {
		if cmd.op not_in cmd.grant {
			out^ = {}
			return .Forbidden
		}
		if r := ps.load(&scope.loc, scope.actor, out, scope.read_only); r != .None {return r}
		r := pv.precheck(out, cmd)
		if r != .None {out^ = {}}
		return r
	}
	source: ps.File_Source
	source.loc = &scope.loc
	now := time.time_to_unix(time.now())
	return ps.mutate(&scope.loc, scope.actor, cmd, ps.file_source(&source, now), out)
}

provider_resolve :: proc(root, name, actor: string) -> (lc.Locator, pv.Reason) {
	loc, r := lc.resolve(root, name)
	#partial switch r {
	case .None:
	case .Bad_Profile: return {}, .Bad_Profile
	case: return {}, .Bad_Locator
	}
	if !lc.valid_name(actor) {return {}, .Bad_Value}
	return loc, .None
}

// Checked construction of a command from untrusted text. An empty string
// means absent.
provider_command :: proc(op: pv.Op, id, driver, env: string, models: []string, has_models: bool) -> (c: pv.Command, ok: bool) {
	c.op = op
	if id != "" {
		if !pv.valid_id(id) {return}
		c.id, _ = pv.text_make(id)
	}
	if driver != "" {
		c.driver, ok = pv.driver_parse(driver)
		if !ok {return c, false}
	}
	if env != "" {
		if !pv.valid_env(env) {return c, false}
		c.env, _ = pv.text_make(env)
		c.has_env = true
	}
	if has_models {
		c.has_custom = true
		for m in models {
			if !pv.models_add(&c.custom, m) {return c, false}
		}
	}
	return c, true
}

provider_fail :: proc(r: pv.Reason) -> int {
	_ = pdfcli.write_all(.Err, "noko: error: provider: ")
	_ = pdfcli.write_all(.Err, pv.reason_text(r))
	_ = pdfcli.write_all(.Err, "\n")
	return pv.reason_exit(r)
}

provider_usage :: proc() -> int {
	_ = pdfcli.write_all(.Err, "noko: error: usage (see noko provider --help)\n")
	return 2
}

provider_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"': strings.write_string(b, "\\\"")
		case c == '\\': strings.write_string(b, "\\\\")
		case c < 0x20:
			hex := "0123456789abcdef"
			strings.write_string(b, "\\u00")
			strings.write_byte(b, hex[c >> 4])
			strings.write_byte(b, hex[c & 15])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
provider_json_instance :: proc(b: ^strings.Builder, v: pv.Instance) {
	strings.write_string(b, `{"id":`)
	provider_json_string(b, v.id)
	strings.write_string(b, `,"driver":`)
	provider_json_string(b, pv.driver_id(v.driver))
	strings.write_string(b, `,"built_in":`)
	strings.write_string(b, v.built_in ? "true" : "false")
	strings.write_string(b, `,"availability":`)
	if v.obs == nil {
		strings.write_string(b, `null,"failures":[],"probed_at":null`)
	} else {
		provider_json_string(b, pv.availability_text(v.obs.state))
		strings.write_string(b, `,"failures":[`)
		if failure := pv.failure_text(v.obs.state); failure != "" {provider_json_string(b, failure)}
		strings.write_string(b, `],"probed_at":"`)
		strings.write_i64(b, v.obs.at)
		strings.write_byte(b, '"')
	}
	strings.write_string(b, `,"custom_models":[`)
	if v.reg != nil {
		for i in 0 ..< v.reg.custom.count {
			if i > 0 {strings.write_byte(b, ',')}
			strings.write_string(b, `{"id":`)
			provider_json_string(b, pv.text_of(&v.reg.custom.items[i]))
			strings.write_byte(b, '}')
		}
	}
	strings.write_string(b, `],"models":[`)
	models: [pv.MAX_VIEW_MODELS]pv.Model_View
	for i in 0 ..< pv.instance_models(v, &models) {
		m := &models[i]
		if i > 0 {strings.write_byte(b, ',')}
		strings.write_string(b, `{"id":`)
		provider_json_string(b, m.id)
		strings.write_string(b, `,"sources":[`)
		if .Default in m.sources {strings.write_string(b, `"default"`)}
		if m.sources == {.Default, .Custom} {strings.write_byte(b, ',')}
		if .Custom in m.sources {strings.write_string(b, `"custom"`)}
		strings.write_string(b, `],"reasoning_efforts":[`)
		if m.effort != "" {provider_json_string(b, m.effort)}
		strings.write_string(b, `]}`)
	}
	strings.write_string(b, `]}`)
}

@(private = "file")
provider_text_instance :: proc(b: ^strings.Builder, verb: Provider_Verb, v: pv.Instance) {
	strings.write_string(b, "id: ")
	strings.write_string(b, v.id)
	strings.write_byte(b, '\n')
	#partial switch verb {
	case .Refresh:
		strings.write_string(b, "availability: ")
		strings.write_string(b, v.obs == nil ? "unknown" : pv.availability_text(v.obs.state))
		strings.write_byte(b, '\n')
	case .Show:
		strings.write_string(b, "driver: ")
		strings.write_string(b, pv.driver_id(v.driver))
		strings.write_string(b, v.built_in ? "\nbuilt_in: yes\n" : "\nbuilt_in: no\n")
		models: [pv.MAX_VIEW_MODELS]pv.Model_View
		for i in 0 ..< pv.instance_models(v, &models) {
			strings.write_string(b, "model: ")
			strings.write_string(b, models[i].id)
			strings.write_byte(b, '\n')
		}
	}
}

// Render the result of one command from its snapshot.
provider_render :: proc(b: ^strings.Builder, verb: Provider_Verb, json: bool, id: string, snap: ^pv.Snapshot) {
	selected: [pv.MAX_VIEW]pv.Instance
	n := pv.selection(snap, id, &selected)
	if json {
		strings.write_string(b, `{"revision":"`)
		strings.write_u64(b, snap.revision)
		strings.write_string(b, verb == .Show ? `","provider":` : `","providers":[`)
	}
	for i in 0 ..< n {
		if json {
			if i > 0 {strings.write_byte(b, ',')}
			provider_json_instance(b, selected[i])
		} else {
			provider_text_instance(b, verb, selected[i])
		}
	}
	if json {strings.write_string(b, verb == .Show ? "}\n" : "]}\n")}
}

provider_main :: proc(args: []string) -> int {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return 0 if pdfcli.write_all(.Out, PROVIDER_HELP) else 1
	}
	a, ok := provider_parse(args)
	if !ok {return provider_usage()}
	choice := approot.choose(.Root in a.seen, process_home())
	loc: lc.Locator
	lr: pv.Reason
	switch choice {
	case .Explicit: loc, lr = provider_resolve(a.root, a.name, a.actor)
	case .Default: loc, lr = default_profile_locator(process_home(), a.actor)
	case .No_Home: lr = .Bad_Locator
	}
	if lr != .None {return provider_fail(lr)}
	expected: u64
	if .Expected in a.seen {
		expected, ok = pv.parse_revision(a.expected)
		if !ok {return provider_fail(.Bad_Revision)}
	}
	if a.verb == .Serve {return provider_serve_main(loc, a.actor, a.operation, expected)}
	if a.verb == .Replace {return provider_replace(&loc, &a, expected, choice == .Default)}

	op: pv.Op
	#partial switch a.verb {
	case .List: op = .List
	case .Show: op = .Show
	case .Add: op = .Add
	case .Update: op = .Update
	case .Refresh: op = .Refresh
	case .Remove: op = .Remove
	}
	// An explicitly empty operand is invalid, not absent.
	if (.Id in a.seen && a.id == "") || (.Driver in a.seen && a.driver == "") || (.Env in a.seen && a.env == "") {
		return provider_fail(.Bad_Value)
	}
	cmd, valid := provider_command(op, a.id, a.driver, a.env, a.models[:a.model_count], a.model_count > 0)
	if !valid {return provider_fail(.Bad_Value)}
	scope := Provider_Scope{loc = loc, actor = a.actor, grant = {op}, expected = expected}
	snap, err := new(pv.Snapshot)
	if err != nil {return provider_fail(.IO)}
	defer free(snap)
	applied := choice == .Default ? default_provider_apply(process_home(), &scope, &cmd, snap) : provider_apply(&scope, &cmd, snap)
	if applied != .None {return provider_fail(applied)}
	if a.verb == .Add || a.verb == .Update {return 0}
	// An unusable models file is reported, and no default is shown from it.
	if reason := snapshot_load_defaults(snap, process_home()); reason != "" {
		_ = pdfcli.write_all(.Err, "noko: model: ")
		_ = pdfcli.write_all(.Err, reason)
		_ = pdfcli.write_all(.Err, "\n")
	}

	b, berr := strings.builder_make_len_cap(0, 1 << 20)
	if berr != nil {return provider_fail(.IO)}
	defer strings.builder_destroy(&b)
	// Removal reports the complete remaining list from its own commit.
	shown := a.verb == .Remove ? "" : a.id
	provider_render(&b, a.verb, a.json, shown, snap)
	if !pdfcli.write_all(.Out, strings.to_string(b)) {
		_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}

@(private = "file")
provider_replace :: proc(loc: ^lc.Locator, args: ^Provider_Args, expected: u64, default_profile: bool) -> int {
	driver, ok := pv.driver_parse(args.driver)
	if !ok || !pv.valid_id(args.id) {return provider_fail(.Bad_Value)}
	if .Env in args.seen && !pv.valid_env(args.env) {return provider_fail(.Bad_Value)}
	for model in args.models[:args.model_count] {
		if !pv.valid_custom_model_input(model) {return provider_fail(.Bad_Value)}
	}
	request := pv.Replacement{
		grant = {namespace = args.actor, id = args.id, rights = {.Add, .Remove}},
		expected = expected,
		id = args.id,
		driver = driver,
		env = args.env,
		custom = args.models[:args.model_count],
	}
	snap, err := new(pv.Snapshot)
	if err != nil {return provider_fail(.IO)}
	defer free(snap)
	if default_profile {
		fresh, reason := default_provider_fresh(process_home(), loc)
		if reason != .None {return provider_fail(reason)}
		if fresh {
			_, reason = pv.replacement_target(snap, args.actor, &request)
			return provider_fail(reason)
		}
	}
	if reason := ps.replace(loc, args.actor, &request, snap); reason != .None {return provider_fail(reason)}
	return 0
}
