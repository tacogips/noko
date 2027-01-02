package workcli

// Arguments after `noko task reconcile`. The switches are a set.

Reconcile_Args :: struct {
	expired_leases: bool,
	dry_run:        bool,
}

// A usage diagnostic is the concatenation of its parts. option borrows from args.
Reconcile_Refusal :: struct {
	before, option, after: string,
}

reconcile_parse :: proc(args: []string) -> (out: Reconcile_Args, refusal: Reconcile_Refusal, ok: bool) {
	i := 0
	for i < len(args) {
		arg := args[i]
		i += 1
		switch arg {
		case "--expired-leases":
			out.expired_leases = true
		case "--dry-run":
			out.dry_run = true
		case "--scope", "--working-dir", "--output":
			return out, {option = arg, after = " is not supported by task commands"}, false
		case "--sink":
			if i >= len(args) || len(args[i]) >= 2 && args[i][:2] == "--" {
				return out, {option = arg, after = " requires a value"}, false
			}
			return out, {option = arg, after = " is not supported for this task command"}, false
		case:
			if len(arg) >= 2 && arg[:2] == "--" {
				return out, {before = "unknown option ", option = arg}, false
			}
			return out, {before = "unexpected task argument ", option = arg}, false
		}
	}
	return out, {}, true
}
