package runhost

// The run modes a plan with version 4 records cannot take. They are the ones
// command runs already refuse.

// typed means the run came through execute_with_turns; Request does not hold it.
// No default, so no caller can forget it.
@(private)
versioned_request_ok :: proc(req: Request, typed: bool) -> bool {
	return !req.pause_uncertain && !req.progress.enabled && req.prompt == {} && !req.profile_mode &&
		!req.has_snapshot && req.inputs.n_pairs == 0 && req.inputs.n_dependencies == 0 &&
		len(req.allow_model) == 0 && !req.durable_window && !typed
}
