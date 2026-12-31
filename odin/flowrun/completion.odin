package flowrun

// The terminal tag is produced by the scheduler after the worker join.
// Preflight errors and stopped runs cannot publish completion.
note_joined_completion :: proc(completed: ^bool, result: ^Run_Result) {
	if completed != nil && (result.term == .Succeeded || result.term == .Failed || result.term == .Step_Limit) {
		completed^ = true
	}
}
