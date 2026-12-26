package modelargs

// Where a launch command needs the configured model and what to add to its
// argv. Pure: whole-token scanning, no file, environment or clock. The owning
// parsers still judge the command. Anything unclear inserts nothing, so they
// report their usual error. See docs/migration/noko-model-discovery.md
// section 5.

import "core:mem"
import "../cliargs"
import mc "../modelconfig"

MAX_NEEDS :: 3

Need :: struct {
	at:         int,  // insert before this index of args
	route:      mc.Route,
	pair:       bool, // --model and --grant-model
	required:   bool, // no model is a refusal
	note:       bool, // a durable legacy run: resume has to repeat the model
	grant_only: bool, // --grant-model after a profile triple
}

Plan :: struct {
	count: int,
	needs: [MAX_NEEDS]Need,
}

@(private)
Form :: enum u8 {
	None,
	Ai_Run,
	Workflow_Run,
	Run,
	Package,
}

// The verbs that launch with a grant typed on this command line.
@(private)
form_of :: proc "contextless" (args: []string) -> (Form, int) {
	package_verb :: proc "contextless" (s: string) -> bool {
		return s == "run" || s == "temp-run"
	}
	switch {
	case len(args) < 2:
	case args[1] == "run":
		return .Run, 2
	case len(args) < 3:
	case args[1] == "ai" && args[2] == "run":
		return .Ai_Run, 3
	case args[1] == "workflow" && args[2] == "run":
		return .Workflow_Run, 3
	case args[1] == "package" && package_verb(args[2]):
		return .Package, 3
	case len(args) >= 4 && args[1] == "workflow" && args[2] == "package" && package_verb(args[3]):
		return .Package, 4
	}
	return .None, 0
}

// The spellings runhost recognizes as a prompt option.
@(private)
prompt_option :: proc "contextless" (s: string) -> bool {
	switch s {
	case "--prompt-limit", "--retry-step-ceiling", "--retry-prompt", "--retry-id", "--if-revision", "--renew-steps":
		return true
	}
	return false
}

@(private)
Selector :: enum u8 {
	None,
	Claude,
	Codex,
	Cursor,
	Antigravity,
	Protocol,
	Http,
}

@(private)
selector_of :: proc "contextless" (form: Form, name: string) -> Selector {
	switch name {
	case "claude": return .Claude
	case "codex": return .Codex if form != .Package else .None
	case "cursor": return .Cursor if form == .Ai_Run else .None
	case "antigravity": return .Antigravity if form == .Workflow_Run || form == .Run else .None
	case "protocol": return .Protocol if form != .Package else .None
	case "http": return .Http if form == .Ai_Run || form == .Workflow_Run else .None
	}
	return .None
}

@(private)
value_route :: proc "contextless" (sel: Selector, value: string) -> (mc.Route, bool) {
	#partial switch sel {
	case .Claude: return .Claude_Code, true
	case .Codex: return .Codex, true
	case .Cursor: return .Cursor, true
	case .Antigravity: return .Antigravity, true
	case .Protocol:
		switch value {
		case "pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp":
			return mc.route_parse(value)
		}
	case .Http:
		switch value {
		case "openai", "anthropic", "gemini", "openrouter", "cursor-api":
			return mc.route_parse(value)
		}
	}
	return .Claude_Code, false
}

@(private)
profile_route :: proc "contextless" (id: string) -> (mc.Route, bool) {
	switch id {
	case "claude": return .Claude_Code, true
	case "codex": return .Codex, true
	case "agy": return .Antigravity, true
	case "pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp":
		return mc.route_parse(id)
	}
	return .Claude_Code, false
}

plan :: proc(args: []string) -> (p: Plan) {
	form, first := form_of(args)
	if form == .None {
		return
	}
	authorized, has_model, has_grant, has_prompt, has_store: bool
	selector: Selector
	selectors, profiles: int
	value: string
	after: int // index following the selector's value
	for i := first; i < len(args); i += 1 {
		tok := args[i]
		name, attached := "", false
		text: string
		if form == .Ai_Run {
			c := cliargs.classify(tok)
			#partial switch c.kind {
			case .Terminator:
				break
			case .Long:
				name = c.name
			case .Long_Attached:
				name, text, attached = c.name, c.value, true
			}
		} else if len(tok) > 2 && tok[:2] == "--" {
			name = tok[2:]
		}
		if tok == "--" {
			break
		}
		switch name {
		case "authorize-launch": authorized = !attached
		case "model": has_model = true
		case "grant-model": has_grant = true
		case "store": has_store = true
		case "profile":
			if form == .Workflow_Run {
				profiles += 1
			}
			continue
		}
		has_prompt ||= prompt_option(tok)
		if s := selector_of(form, name); s != .None {
			selectors += 1
			selector = s
			if attached {
				value, after = text, i + 1
			} else if i + 1 < len(args) && len(args[i + 1]) > 0 && args[i + 1][0] != '-' {
				value, after = args[i + 1], i + 2
			} else {
				value, after = "", 0
			}
		}
	}
	if !authorized {
		return
	}

	if profiles > 0 {
		if selectors != 0 || profiles > MAX_NEEDS {
			return
		}
		for i := first; i < len(args) && args[i] != "--"; i += 1 {
			if args[i] != "--profile" || i + 3 >= len(args) {
				continue
			}
			route, known := profile_route(args[i + 1])
			if !known || (i + 4 < len(args) && args[i + 4] == "--grant-model") {
				continue
			}
			p.needs[p.count] = {at = i + 4, route = route, required = true, grant_only = true}
			p.count += 1
		}
		return
	}

	if selectors != 1 || after == 0 {
		return
	}
	route, known := value_route(selector, value)
	if !known {
		return
	}
	need := Need{at = after, route = route}
	switch selector {
	case .Claude:
		if has_model {
			return
		}
		need.required = form != .Ai_Run && has_prompt
		need.note = has_store && form != .Ai_Run
	case .Codex:
		if has_model {
			return
		}
		need.required = form != .Ai_Run
	case .Antigravity:
		if has_model {
			return
		}
		need.required = true
	case .Cursor, .Protocol, .Http:
		if has_model || has_grant {
			return
		}
		need.required, need.pair = true, true
	case .None:
		return
	}
	p.needs[0] = need
	p.count = 1
	return
}

Fill_Failure :: enum u8 {
	None,
	Missing, // a required route has no configured model
	Memory,
}

// Insert the configured models, whose strings the result borrows from c. missing
// names the route only when failure is Missing. When nothing is inserted the
// result is args itself.
fill :: proc(args: []string, p: ^Plan, c: ^mc.Config, a: mem.Allocator) -> (out: []string, missing: mc.Route, failure: Fill_Failure) {
	models: [MAX_NEEDS]string
	extra := 0
	for n, i in p.needs[:p.count] {
		models[i] = mc.resolve(c, n.route, "").model
		if models[i] == "" {
			if n.required {
				return nil, n.route, .Missing
			}
			continue
		}
		extra += 4 if n.pair else 2
	}
	if extra == 0 {
		return args, {}, .None
	}
	built, err := make([]string, len(args) + extra, a)
	if err != nil {
		return nil, {}, .Memory
	}
	from, to := 0, 0
	for n, i in p.needs[:p.count] {
		if models[i] == "" {
			continue
		}
		to += copy(built[to:], args[from:n.at])
		from = n.at
		if !n.grant_only {
			built[to], built[to + 1] = "--model", models[i]
			to += 2
		}
		if n.pair || n.grant_only {
			built[to], built[to + 1] = "--grant-model", models[i]
			to += 2
		}
	}
	copy(built[to:], args[from:])
	return built, {}, .None
}
