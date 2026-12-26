package gitstep

// The decision tables of docs/migration/noko-git-steps.md section 8. The Quint
// model (git_step.qnt) replays these procedures.

// What the reflog scan and the branch showed about this ticket's earlier work.
Seen :: struct {
	scan_ok, elsewhere, entry, contained, at_tip, tip_is_parent, repeated: bool,
}
Before_Commit :: enum u8 {Prepare, Sync, Done, Refuse, Lost}

before_commit :: proc "contextless" (s: Seen) -> Before_Commit {
	switch {
	case !s.scan_ok:                  return .Lost if s.repeated else .Refuse
	case s.elsewhere:                 return .Lost
	case !s.entry:                    return .Prepare
	case s.contained && s.at_tip:     return .Sync
	case s.contained:                 return .Done
	case s.tip_is_parent:             return .Prepare
	}
	return .Lost
}

// What the branch and reflog showed after an update attempt.
Updated :: struct {
	observed, tip_is_candidate, own_contained, own_at_tip, update_failed, tip_is_parent: bool,
}
After_Update :: enum u8 {Sync_Candidate, Sync_Own, Done_Own, Ref_Update, Moved, Lost}

after_update :: proc "contextless" (u: Updated) -> After_Update {
	switch {
	case !u.observed:                         return .Lost
	case u.tip_is_candidate:                  return .Sync_Candidate
	case u.own_contained:                     return .Sync_Own if u.own_at_tip else .Done_Own
	case u.update_failed && u.tip_is_parent:  return .Ref_Update
	case u.update_failed:                     return .Moved
	}
	return .Lost
}

// What the remote branch shows, relative to the commit to be pushed.
Remote_Tip :: enum u8 {Unreadable, Missing, Parent, Commit, Other}
Before_Push :: enum u8 {Already, Send, Unreachable, Diverged, Lost}

before_push :: proc "contextless" (tip: Remote_Tip, repeated: bool) -> Before_Push {
	switch tip {
	case .Commit:           return .Already
	case .Parent:           return .Send
	case .Missing, .Other:  return .Lost if repeated else .Diverged
	case .Unreadable:       return .Lost if repeated else .Unreachable
	}
	return .Lost
}

After_Push :: enum u8 {Pushed, Rejected, Lost}

after_push :: proc "contextless" (tip: Remote_Tip, exit_ok: bool) -> After_Push {
	#partial switch tip {
	case .Commit: return .Pushed
	case .Parent: return .Lost if exit_ok else .Rejected
	}
	return .Lost
}

// The push permission never follows from the commit permission.
push_allowed :: proc "contextless" (commit, push: bool) -> bool {
	return commit && push
}
