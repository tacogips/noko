package eventvalidation

// Requested lookup scope. Auto covers omission, `auto` and `all`.
Scope :: enum u8 {
	Auto,
	Project,
	User,
}

// The facts say which admitted directory is the catalog authority directory.
// An explicit scope needs exactly its own binding. Ambiguity is refused.
scope_admitted :: proc "contextless" (scope: Scope, is_project, is_personal: bool) -> bool {
	switch scope {
	case .Auto:
		return true
	case .Project:
		return is_project && !is_personal
	case .User:
		return is_personal && !is_project
	}
	return false
}
