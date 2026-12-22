package runhost

// Pure policy for reading a completed pre-plan profile run that sealed the
// earlier Claude model. It allocates nothing and performs no IO. The policy
// never grants a launch, a write or a selection. See
// docs/migration/noko-read-terminal-legacy-profile.md.

@(private)
History_Catalog :: enum u8 {Invalid, Current, Historical}

// Ordinary keeps every existing strict rule. A historical catalog never takes
// the ordinary outcome. It is refused or shown as a final view.
@(private)
History_Decision :: enum u8 {Ordinary, Refused, Final_View}

@(private)
History_Facts :: struct {
	cli, guarded:                 bool,
	op:                           Operation,
	kind:                         Binding_Kind,
	version:                      Policy_Version,
	catalog:                      History_Catalog,
	integrity, terminal, receipt: bool,
}

// Only the unguarded workflow CLI may observe, and only by status or resume.
@(private)
history_caller :: proc "contextless" (cli, guarded: bool, op: Operation) -> bool {
	return cli && !guarded && (op == .Status || op == .Resume)
}

// Plan bindings share the profile kind, so both axes are checked.
@(private)
history_binding :: proc "contextless" (kind: Binding_Kind, version: Policy_Version) -> bool {
	return kind == .Profile && version == .Legacy
}

@(private)
history_decide :: proc "contextless" (f: History_Facts) -> History_Decision {
	if f.catalog != .Historical {return .Ordinary}
	if !history_caller(f.cli, f.guarded, f.op) || !history_binding(f.kind, f.version) {return .Refused}
	return .Final_View if f.integrity && f.terminal && f.receipt else .Refused
}
