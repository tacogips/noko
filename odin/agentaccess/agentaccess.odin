package agentaccess

// The access level of a workflow agent node, shared by both workflow compilers.
// It imports nothing, so a package that must not reach Miko or the adapter can
// still hold a level. flowrun holds the one conversion to Miko's type.

KEY :: "agentSandbox"

// Locked is the zero value and runs no tool. It is not a legal authored value.
Level :: enum u8 {
	Locked,
	Read_Only,
	Workspace_Write,
	Danger_Full_Access,
}

// None: the node is not an agent node.
Source :: enum u8 {
	None,
	Default,
	Stated,
	Legacy,
}

Access :: struct {
	level:  Level,
	source: Source,
}

// The operator-visible name of a level; "" if out of range.
name :: proc "contextless" (l: Level) -> string {
	switch l {
	case .Locked:             return "no-tools"
	case .Read_Only:          return "read-only"
	case .Workspace_Write:    return "workspace-write"
	case .Danger_Full_Access: return "danger-full-access"
	}
	return ""
}

source_name :: proc "contextless" (s: Source) -> string {
	switch s {
	case .None:    return ""
	case .Default: return "default"
	case .Stated:  return "stated"
	case .Legacy:  return "legacy"
	}
	return ""
}

// The three authored values only, byte for byte. "no-tools" and "" do not parse.
parse :: proc "contextless" (text: string) -> (Level, bool) {
	switch text {
	case "read-only":          return .Read_Only, true
	case "workspace-write":    return .Workspace_Write, true
	case "danger-full-access": return .Danger_Full_Access, true
	}
	return .Locked, false
}

// THE default, and the only place it exists. An omitted value is
// danger-full-access. A stated value is taken as written and never widened.
resolve :: proc "contextless" (text: string, present: bool) -> (a: Access, ok: bool) {
	if !present {
		return Access{.Danger_Full_Access, .Default}, true
	}
	level, parsed := parse(text)
	if !parsed {
		return {}, false
	}
	return Access{level, .Stated}, true
}

// What an agent node of a record sealed before this change runs with.
legacy :: proc "contextless" () -> Access {
	return Access{.Locked, .Legacy}
}
