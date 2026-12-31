package thread_spec

import "core:strings"

Invocation_Mode :: enum u8 {Invalid, Read, Preview, Apply, Status, Saved_Preview}

Invocation :: struct {
	id: ID,
	mode: Invocation_Mode,
	account, reader_account: string,
	operands: Operands,
	apply, confirm, assertion, snapshot, step, file_grant: string,
	reader_grant, related: string,
}

hex :: proc "contextless" (s: string, size: int) -> bool {
	if len(s) != size {return false}
	for c in transmute([]u8)s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}

parse :: proc(args: []string) -> (Invocation, bool) {
	if len(args) == 0 {return {}, false}
	id := lookup(args[0])
	entry := row(id)
	if entry.id == .Invalid {return {}, false}
	out := Invocation{id = id}
	grant: string
	plan := false
	for i := 1; i < len(args); i += 1 {
		flag, value, attached := split_once(args[i], "=")
		if !strings.has_prefix(flag, "--") {return {}, false}
		name := flag[2:]
		if name == "plan" {
			if attached || plan {return {}, false}
			plan = true
			continue
		}
		slot: ^string
		switch name {
		case "account": slot = &out.account
		case "grant": slot = &grant
		case "reader-account": slot = &out.reader_account
		case "reader-grant": slot = &out.reader_grant
		case "related-grant": slot = &out.related
		case "read-grant": slot = &out.file_grant
		case "apply", "status":
			if out.mode != .Invalid {return {}, false}
			out.mode = .Apply if name == "apply" else .Status
			slot = &out.apply
		case "confirm": slot = &out.confirm
		case "confirm-id": slot = &out.assertion
		case "snapshot": slot = &out.snapshot
		case "step": slot = &out.step
		case:
			for candidate, key in KEYS {
				if candidate != "" && name == candidate && key in (entry.required | entry.optional) {
					slot = &out.operands.values[key]
					if !attached && boolean(key) && (i + 1 == len(args) || strings.has_prefix(args[i+1], "--")) {
						attached, value = true, "true"
					}
					break
				}
			}
		}
		if slot == nil || slot^ != "" {return {}, false}
		if !attached {
			i += 1
			if i == len(args) || strings.has_prefix(args[i], "--") {return {}, false}
			value = args[i]
		}
		if value == "" {return {}, false}
		slot^ = value
	}
	if !alias(out.account) || grant != entry.name {return {}, false}
	if out.snapshot != "" || out.step != "" {
		if !saved(entry) || !plan || out.mode != .Invalid || out.snapshot == "" || !identifier(out.step) ||
			out.operands != {} || out.file_grant != "" || out.confirm != "" || out.assertion != "" {return {}, false}
		out.mode = .Saved_Preview
		return out, true // exact rights are checked against the selected stored operands
	}
	if !valid(id, out.operands) {return {}, false}
	reader, _ := reader_need(id, out.operands)
	if reader != .Invalid {
		if !alias(out.reader_account) || out.reader_grant != row(reader).name {return {}, false}
	} else if out.reader_account != "" || out.reader_grant != "" {return {}, false}
	if other, _ := related_need(id, out.operands); other != .Invalid {
		op, account, found := split_once(out.related, "@")
		if !found || op != row(other).name || account != out.account {return {}, false}
	} else if out.related != "" {return {}, false}
	if entry.mode == .File {
		if out.file_grant == "" || out.file_grant != out.operands.values[.Input] {return {}, false}
	} else if out.file_grant != "" {return {}, false}
	if entry.mode != .Effect {
		if plan || out.mode != .Invalid || out.confirm != "" || out.assertion != "" {return {}, false}
		out.mode = .Read
		return out, true
	}
	if plan && out.mode == .Invalid {out.mode = .Preview}
	if out.mode == .Apply {
		if plan ||
			!hex(out.apply, 32) || !hex(out.confirm, 64) || out.assertion != target(id, out.operands) {return {}, false}
	} else if out.confirm != "" || out.assertion != "" ||
		(out.mode == .Status && (plan || !hex(out.apply, 32))) ||
		(out.mode != .Status && out.mode != .Preview) {return {}, false}
	return out, true
}
