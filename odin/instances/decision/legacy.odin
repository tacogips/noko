package instancedecision

// Pure choices of the historical GraphQL callers
// (docs/migration/noko-instance-public-compatibility.md, "Explicit grants").
// Every input is launch data or a decoded request value. No storage or IO.

// Launch data only. A request never changes it.
Grant :: struct {
	catalog:        bool,
	extra:          bool, // the other partition is granted too
	launch:         Scope,
	workflow_scope: Workflow_Scope, // of the granted catalog, User or Project
}

// The partition of one request. An omitted scope is the launch partition.
partition :: proc "contextless" (g: Grant, has_scope: bool, requested: Scope) -> (Scope, bool) {
	if !has_scope || requested == g.launch { return g.launch, true }
	if g.catalog && g.extra { return requested, true }
	return g.launch, false
}

// Only the catalog grant lets a write omit its revision.
expectation :: proc "contextless" (g: Grant, has_revision: bool) -> (Expectation, bool) {
	if has_revision { return .Explicit, true }
	return .Implicit, g.catalog
}

// Auto means the one granted catalog. Another catalog is never consulted.
selector_granted :: proc "contextless" (g: Grant, selector: Workflow_Scope) -> bool {
	return g.catalog && (selector == .Auto || selector == g.workflow_scope)
}
