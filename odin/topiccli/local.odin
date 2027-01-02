// The repository grammar of create, set-policy, show and list. One positional
// slug selects it. Values are consumed before operands are identified, and the
// remaining options are decoded by the explicit parser so no rule is repeated.
package topiccli

import tp "../topics"

// The first MainBot, profile and target of the local default store.
LOCAL_BOT :: "1"
LOCAL_SCOPE :: "local"
MAX_SLUG :: 63
TOPIC_SELECTOR_PREFIX :: "topic:"

REPO_OPTION :: "--repo"
PROJECT_OPTION :: "--project"
SYNC_OPTION :: "--sync-mode"

Variant :: enum u8 {
	None,
	Project,
	Repo,
}

@(private)
MAX_LOCAL_ARGS :: 128

@(private)
flag_shaped :: proc(s: string) -> bool {
	return len(s) > 0 && s[0] == '-'
}

@(private)
flag_of :: proc(s: string) -> (Flag, bool) {
	for name, f in FLAG_NAMES {
		if s == name {return f, true}
	}
	return .Store, false
}

// True when the arguments after the action belong to this grammar.
@(private)
repository_form :: proc(a: Action, rest: []string) -> bool {
	if a == .List {return len(rest) == 2 && rest[0] == FLAG_NAMES[.Output]}
	if a != .Create && a != .Show && a != .Set_Policy {return false}
	i := 0
	for i < len(rest) {
		arg := rest[i]
		if !flag_shaped(arg) {return true}
		if f, known := flag_of(arg); known && f in SWITCH_FLAGS {
			i += 1
		} else if arg == PROJECT_OPTION && (i + 1 >= len(rest) || flag_shaped(rest[i + 1])) {
			i += 1
		} else {
			i += 2
		}
	}
	return false
}

// One optional topic: prefix, then 1..63 lowercase letters, digits or hyphens
// starting with a letter or digit.
@(private)
slug_of :: proc(operand: string) -> (slug: string, ok: bool) {
	slug = operand
	if len(slug) >= len(TOPIC_SELECTOR_PREFIX) && slug[:len(TOPIC_SELECTOR_PREFIX)] == TOPIC_SELECTOR_PREFIX {
		slug = slug[len(TOPIC_SELECTOR_PREFIX):]
	}
	if len(slug) < 1 || len(slug) > MAX_SLUG || slug[0] == '-' {return "", false}
	for c in transmute([]u8)slug {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return "", false}
	}
	return slug, true
}

@(private)
Arg_List :: struct {
	items: [MAX_LOCAL_ARGS]string,
	n:     int,
}

@(private)
push_args :: proc(l: ^Arg_List, values: ..string) -> bool {
	if l.n + len(values) > len(l.items) {return false}
	for v in values {
		l.items[l.n] = v
		l.n += 1
	}
	return true
}

@(private)
parse_repository :: proc(a: Action, rest: []string) -> (req: Request, usage: Usage) {
	if a == .List {
		// The local defaults complete the explicit form, as for the other commands.
		full := [?]string{ACTION_NAMES[.List], FLAG_NAMES[.Store], LOCAL_SCOPE, FLAG_NAMES[.Bot], LOCAL_BOT, FLAG_NAMES[.Output], rest[1]}
		req, usage = parse_explicit(full[:])
		if usage != .None {return {}, .Bad}
		when MUTANT == "local_list_unbound" {req.bot = 0}
		// The store placeholder is never opened.
		req.store, req.local = "", true
		return req, .None
	}
	others: Arg_List
	slug, path: string
	variant: Variant
	sync: tp.Sync_Request
	explicit := false
	i := 0
	for i < len(rest) {
		arg := rest[i]
		i += 1
		if !flag_shaped(arg) {
			ok: bool
			if slug != "" {return {}, .Bad}
			slug, ok = slug_of(arg)
			if !ok {return {}, .Bad}
			continue
		}
		has_value := i < len(rest) && !flag_shaped(rest[i]) && rest[i] != ""
		switch arg {
		case PROJECT_OPTION:
			if a != .Create || variant != .None {return {}, .Bad}
			variant = .Project
			if has_value {
				path = rest[i]
				i += 1
			}
		case REPO_OPTION:
			if a != .Create || variant != .None || !has_value {return {}, .Bad}
			variant, path = .Repo, rest[i]
			i += 1
		case SYNC_OPTION:
			if a == .Show || sync != .Omitted || !has_value {return {}, .Bad}
			switch rest[i] {
			case "bundle": sync = .Bundle
			case "presynced": sync = .Presynced
			case "remote-ref": sync = .Remote_Ref
			case: return {}, .Bad
			}
			i += 1
		case:
			flag, known := flag_of(arg)
			if !known {return {}, .Bad}
			if flag not_in POLICY_FLAGS {explicit = true}
			if !push_args(&others, arg) {return {}, .Bad}
			if flag in SWITCH_FLAGS {continue}
			if !has_value {return {}, .Bad}
			if !push_args(&others, rest[i]) {return {}, .Bad}
			i += 1
		}
	}
	if slug == "" || (a == .Create && sync != .Omitted && variant != .Repo) {return {}, .Bad}

	// Complete the explicit argument list with the selected topic.
	topic_buf: [len(TOPIC_SELECTOR_PREFIX) + MAX_SLUG]u8
	n := copy(topic_buf[:], TOPIC_SELECTOR_PREFIX)
	n += copy(topic_buf[n:], slug)
	full: Arg_List
	ok := push_args(&full, ACTION_NAMES[a], FLAG_NAMES[.Topic], string(topic_buf[:n]))
	ok = ok && push_args(&full, ..others.items[:others.n])
	if !explicit {
		// The local defaults. The order and revision are read under the store lock.
		ok = ok && push_args(&full, FLAG_NAMES[.Store], LOCAL_SCOPE, FLAG_NAMES[.Bot], LOCAL_BOT)
		if a == .Create {ok = ok && push_args(&full, FLAG_NAMES[.Title], slug, FLAG_NAMES[.Order], "0")}
		if is_write(a) {
			operation: string
			#partial switch a {
			case .Create: operation = OPERATION_PREFIX + "create"
			case .Set_Policy: operation = OPERATION_PREFIX + "set-policy"
			}
			ok = ok && push_args(&full, FLAG_NAMES[.Profile], LOCAL_SCOPE, FLAG_NAMES[.Target], LOCAL_SCOPE,
				FLAG_NAMES[.Operation], operation, FLAG_NAMES[.Write], FLAG_NAMES[.Expected], "0")
		}
	}
	if !ok {return {}, .Bad}
	req, usage = parse_explicit(full.items[:full.n])
	if usage != .None {return {}, .Bad}
	// The store placeholder is never opened.
	if !explicit {req.store = ""}
	req.positional, req.local = true, !explicit
	req.variant, req.path, req.sync = variant, path, sync
	if sync == .Remote_Ref {return req, .Unsupported_Mode}
	return req, .None
}
