package delegate

// The private instance and topic directory identify an authority. A pristine
// authority has no committed policy image and never carries a revision.
Topic_File :: struct {device, inode: u64}
Topic_Mode :: enum u8 {Invalid, Pristine, Bound}
Topic_Binding :: struct {
	app, directory: Topic_File,
	bot, revision: u64,
	mode: Topic_Mode,
}
Topic_Authority :: struct {
	binding: Topic_Binding,
	active: bool,
}

Topic_Reason :: enum u8 {
	Invalid_Grant,
	Allowed,
	Wrong_Owner,
	Missing,
	Stale,
	Inactive,
	Busy,
	Unsafe,
	Corrupt,
	Unavailable,
	Out_Of_Memory,
	Cancelled,
	Paths_Refused,
	Thread_Unavailable,
}

topic_reason :: proc(reason: Topic_Reason) -> string {
	switch reason {
	case .Invalid_Grant: return "launch_grant_invalid"
	case .Allowed: return ""
	case .Wrong_Owner: return "topic_wrong_owner"
	case .Missing: return "topic_missing"
	case .Stale: return "topic_stale"
	case .Inactive: return "topic_inactive"
	case .Busy: return "topic_busy"
	case .Unsafe: return "topic_unsafe"
	case .Corrupt: return "topic_corrupt"
	case .Unavailable: return "topic_unavailable"
	case .Out_Of_Memory: return "out_of_memory"
	case .Cancelled: return "cancelled"
	case .Paths_Refused: return "launch_paths_refused"
	case .Thread_Unavailable: return "thread_unavailable"
	}
	return "launch_grant_invalid"
}

// The caller binds the canonical topic ID at lookup and in the exact grant.
decide_topic :: proc(current: Topic_Authority, captured: Topic_Binding, grant: bool) -> Topic_Reason {
	binding := current.binding
	if captured.app != binding.app || captured.directory != binding.directory || captured.bot != binding.bot {
		return .Wrong_Owner
	}
	if binding.mode == .Invalid {return .Missing}
	if captured.mode != binding.mode || captured.revision != binding.revision {return .Stale}
	if binding.mode == .Bound && !current.active {return .Inactive}
	if !grant {return .Invalid_Grant}
	return .Allowed
}
