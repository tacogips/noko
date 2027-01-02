package sessionstatus

// The only data a surface derives from one confirmed session receipt.
// `terminal` is false for a confirmed nonterminal head. Otherwise `cause` is
// the static CLI cause name. runhost owns the decision that builds it.
Session_Status :: struct {
	session_id, revision: u64,
	terminal:             bool,
	cause:                string,
}
