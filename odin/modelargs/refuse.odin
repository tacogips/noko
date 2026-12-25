package modelargs

// Which typed model a launch command cannot carry. Pure. It names the route
// for the message only: the owning parser and the grant rules still judge every
// command, so anything unclear is left to them.

import "../cliargs"
import mc "../modelconfig"

// The forms of `plan` and the two verbs that repeat a grant.
@(private)
judged_form :: proc "contextless" (args: []string) -> (Form, int) {
	if len(args) >= 3 && args[1] == "workflow" && (args[2] == "resume" || args[2] == "continue") {
		return .Workflow_Run, 3
	}
	return form_of(args)
}

// The first route whose typed model breaks its rule. An empty value and a
// separate value that looks like an option are the parser's to report.
refused :: proc(args: []string) -> (route: mc.Route, bad: bool) {
	form, first := judged_form(args)
	if form == .None {
		return
	}
	models: [8]string
	count, selectors, profiles: int
	selector: Selector
	value: string
	for i := first; i < len(args) && args[i] != "--"; i += 1 {
		tok := args[i]
		name, text := "", ""
		attached := false
		if form == .Ai_Run {
			c := cliargs.classify(tok)
			#partial switch c.kind {
			case .Long:
				name = c.name
			case .Long_Attached:
				name, text, attached = c.name, c.value, true
			}
		} else if len(tok) > 2 && tok[:2] == "--" {
			name = tok[2:]
		}
		if !attached && i + 1 < len(args) && !option_like(form, args[i + 1]) {
			text = args[i + 1]
		}
		switch name {
		case "model", "grant-model", "allow-model":
			if text != "" && count < len(models) {
				models[count] = text
				count += 1
			}
		case "profile":
			if form == .Workflow_Run {
				profiles += 1
			}
		case:
			if s := selector_of(form, name); s != .None {
				selectors += 1
				selector, value = s, text
			}
		}
	}
	if profiles > 0 {
		for i := first; selectors == 0 && i + 5 < len(args) && args[i] != "--"; i += 1 {
			if args[i] != "--profile" || args[i + 4] != "--grant-model" || option_like(form, args[i + 5]) {
				continue
			}
			r, known := profile_route(args[i + 1])
			if known && args[i + 5] != "" && !mc.model_ok(r, args[i + 5]) {
				return r, true
			}
		}
		return
	}
	r, known := value_route(selector, value)
	if selectors != 1 || !known {
		return
	}
	for m in models[:count] {
		if !mc.model_ok(r, m) {
			return r, true
		}
	}
	return
}

@(private)
option_like :: proc "contextless" (form: Form, s: string) -> bool {
	return len(s) > 0 && s[0] == '-' && (form == .Ai_Run || (len(s) > 1 && s[1] == '-'))
}
