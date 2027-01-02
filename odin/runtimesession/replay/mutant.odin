package main

// The off-by-one control of the design: a wrapper whose dispatch allows
// dispatches < 2 and ignores the Idle requirement. It is compiled into the
// replay runner only with -define:RS_MUTANT=true and is the one place the
// replay touches flowapi directly. Production never builds this file's
// behavior: dispatch() in main.odin calls rs.rs_dispatch unless MUTANT is set.

import flowapi "../../flowapi"
import rs ".."

mutant_dispatch :: proc(s: ^rs.Runtime_Session) -> bool {
	if s.base.dispatches >= 2 { return false }
	if !flowapi.session_dispatch(&s.base) { return false }
	s.read = .Granted
	return true
}
