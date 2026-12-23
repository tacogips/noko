package catalog

// Activation is a launch admission control beside the live state. It never
// changes definition bytes, history, revision or ownership. These decisions are
// pure so that adapters and replays share one rule.

// Only the verified local owner may change activation.
ACTIVATION_OWNER :: "local"

// The requested setter. Strings borrow the caller storage for the call.
// origin carries only authority and ID. An omitted precondition takes the
// current value under the writer lock.
Activation_Request :: struct {
 id: string,
 active: bool,
 origin: Snapshot,
 has_origin: bool,
 expected: Snapshot,
 has_expected: bool,
 expected_active: bool,
 has_expected_active: bool,
}

// key.id borrows the request ID. changed is false for a matching no-op.
Activation_Result :: struct {
 key: Snapshot,
 active: bool,
 changed: bool,
}

Activation_Error :: enum { None, Missing, Reserved, Conflict, Pinned }
Activation_Decision :: struct {
 error: Activation_Error,
 write: bool,
 next: Head,
}

// Absent, hidden and tombstoned targets are indistinguishable and are refused
// before a claim or a revision can show.
activation_target :: proc(head: Head, exists: bool) -> Activation_Error {
 if !exists || !head.user_owned || !head.live { return .Missing }
 if head.claimed { return .Reserved }
 return .None
}

// Both preconditions are compared before equality with the desired state, so a
// stale request conflicts even when the requested state already holds.
decide_activation :: proc(head: Head, exists: bool, expected: Snapshot, expected_active, desired, exclusive_fence: bool) -> Activation_Decision {
 if e := activation_target(head, exists); e != .None { return {e, false, head} }
 if head.key != expected || head.inactive == expected_active { return {.Conflict, false, head} }
 if !exclusive_fence { return {.Pinned, false, head} }
 next := head
 next.inactive = !desired
 return {.None, next.inactive != head.inactive, next}
}

Launch_Admission :: enum { None, Missing, Inactive }

// Every new selection needs a live and active head.
launch_admission :: proc(head: Head, exists: bool) -> Launch_Admission {
 if !exists || !head.live { return .Missing }
 if head.inactive { return .Inactive }
 return .None
}
