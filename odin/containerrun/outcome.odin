package containerrun

// What one start came to, decided from the runner's answer and from whether the
// container's removal was confirmed (section 7.4). Pure.

import cr "../commandrun"

Outcome :: enum u8 {Not_Launched, Result, Engine_Failed, Timed_Out, Stopped, Lost}

// The exit status the engine client uses for its own errors.
@(private)
ENGINE_EXIT :: 125

// The stored text of a start the engine refused or broke.
ENGINE_FAILED :: `{"status":"engine_failed","stage":"run"}`

// A client that ended on its own with the program's status removed the container
// itself (--rm). Every other start that may have happened needs a removal.
needs_removal :: proc "contextless" (status: cr.Run_Status, end: cr.End) -> bool {
	switch status {
	case .Not_Launched: return false
	case .Ended: return end.kind != .Exited || end.code == ENGINE_EXIT
	case .Cancelled, .Lost: return true
	}
	return true
}

// removed is read only where needs_removal is true.
settle :: proc "contextless" (status: cr.Run_Status, end: cr.End, removed: bool) -> Outcome {
	switch status {
	case .Not_Launched: return .Not_Launched
	case .Lost: return .Lost
	case .Cancelled: return .Stopped if removed else .Lost
	case .Ended:
		if end.kind == .Exited && end.code != ENGINE_EXIT {return .Result}
		if !removed {return .Lost}
		return .Timed_Out if end.kind == .Timed_Out else .Engine_Failed
	}
	return .Lost
}
