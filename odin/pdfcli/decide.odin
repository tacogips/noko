package pdfcli

// Pure routing, option tables and argv decoding (design sections 3 and 5).
//
// `decide` is total, allocates nothing and performs no effect: no file is
// touched and no environment or standard input is read. `tail` is argv after
// `noko pdf`. Strings are bytes; nothing is trimmed or case-folded.

import "../cliargs"

@(private) OPT_PAGES    :: 0
@(private) OPT_MAX_TEXT :: 1

@(private, rodata)
PAGES_OPTIONS := [1]cliargs.Option_Spec{{long = "pages", arity = .Value}}

@(private, rodata)
TEXT_OPTIONS := [2]cliargs.Option_Spec {
	{long = "pages", arity = .Value},
	{long = "max-text-bytes", arity = .Value},
}

// The option table of a command. Info has none.
@(private)
options_of :: proc "contextless" (c: Command) -> []cliargs.Option_Spec {
	#partial switch c {
	case .Pages:
		return PAGES_OPTIONS[:]
	case .Text:
		return TEXT_OPTIONS[:]
	}
	return nil
}

@(private)
usage :: proc "contextless" (s: Stop) -> Decision {
	return Decision{kind = .Usage, stop = s}
}

@(private)
command_of :: proc "contextless" (word: string) -> Command {
	switch word {
	case "info":  return .Info
	case "pages": return .Pages
	case "text":  return .Text
	case "outline": return .Outline
	}
	return .None
}

// Design section 3.1. `buf` needs at least PDF_ITEMS items.
decide :: proc(tail: []string, buf: []cliargs.Item) -> Decision {
	if len(tail) > 0 {
		cmd := command_of(tail[0])
		if cmd != .None {
			return decide_command(cmd, tail[1:], buf)
		}
		if cliargs.classify(tail[0]).kind == .Positional {
			return usage(.Unknown_Command)
		}
	}
	spec := cliargs.Command_Spec{options = nil, remote = {}, max_positionals = 0}
	p := cliargs.parse(tail, spec, buf)
	switch p.outcome {
	case .Reject:
		return Decision{kind = .Usage, stop = .Syntax, diag = p.diag, offset = 0}
	case .Help:
		return Decision{kind = .Help, stop = .Help}
	case .Dispatch:
	}
	return usage(.Command_Required)
}

@(private)
find_value :: proc "contextless" (items: []cliargs.Item, opt: int) -> (value: string, found: bool) {
	for it in items {
		if it.kind == .Value && int(it.opt) == opt {
			return it.value, true
		}
	}
	return "", false
}

// ALPHA *(ALPHA / DIGIT / "+" / "-" / ".") "://"
@(private)
has_url_prefix :: proc "contextless" (s: string) -> bool {
	alpha :: proc "contextless" (c: u8) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
	}
	if len(s) == 0 || !alpha(s[0]) {
		return false
	}
	k := 1
	for k < len(s) {
		c := s[k]
		if alpha(c) || (c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.' {
			k += 1
			continue
		}
		break
	}
	return k + 3 <= len(s) && s[k] == ':' && s[k + 1] == '/' && s[k + 2] == '/'
}

@(private)
decide_command :: proc(cmd: Command, rest: []string, buf: []cliargs.Item) -> Decision {
	spec := cliargs.Command_Spec{options = options_of(cmd), remote = {}, max_positionals = 1}
	p := cliargs.parse(rest, spec, buf)
	switch p.outcome {
	case .Reject:
		return Decision{kind = .Usage, stop = .Syntax, diag = p.diag, offset = 1, command = cmd}
	case .Help:
		return Decision{kind = .Help, stop = .Help}
	case .Dispatch:
	}
	if p.target != .Local {
		return usage(.Syntax)
	}
	operands := len(p.rest)
	path := ""
	for it in p.items {
		if it.kind == .Positional {
			operands += 1
			path = it.value
		}
	}
	if operands == 0 {
		return usage(.File_Required)
	}
	if operands > 1 {
		return usage(.File_Arity)
	}
	if len(p.rest) == 1 {
		path = p.rest[0]
	}
	if len(path) == 0 {
		return usage(.File_Invalid)
	}
	for k in 0 ..< len(path) {
		if path[k] == 0 {
			return usage(.File_Invalid)
		}
	}
	if path == "-" {
		return usage(.File_Stdin)
	}
	if len(path) > MAX_PATH_BYTES {
		return usage(.File_Too_Long)
	}
	if has_url_prefix(path) {
		return usage(.File_Url)
	}

	req := Request {
		command        = cmd,
		path           = path,
		selection      = Selection{all = true},
		max_text_bytes = DEFAULT_TEXT_BYTES,
	}
	if spec_text, has := find_value(p.items, OPT_PAGES); has {
		sel, stop := parse_pages(spec_text)
		if stop != .None {
			return usage(stop)
		}
		req.selection = sel
	}
	if cmd == .Text {
		if limit_text, has := find_value(p.items, OPT_MAX_TEXT); has {
			limit, ok := parse_text_limit(limit_text)
			if !ok {
				return usage(.Max_Text_Invalid)
			}
			req.max_text_bytes = limit
		}
	}
	return Decision{kind = .Run, command = cmd, request = req}
}
