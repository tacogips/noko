#+build darwin
package runhost

// Pure admission for the typed library calls
// (docs/migration/noko-library-consumer.md). Production uses it before it
// delegates and again at the owned revision fence. Nothing here opens a file,
// reads a clock or grants a launch.

import fr "../flowrun"
import rs "../runstate"

Library_Op :: enum u8 {Inspect, Run, Status, Resume, Rerun}

Library_Route :: enum u8 {Refuse, Inspect, Create, Status, Resume, Derive}

Library_Authority :: enum u8 {Absent, Valid, Invalid}

// observed is unknown before an owner holds the parent.
Library_Shape :: struct {
	well_formed: bool,
	authority:   Library_Authority,
	expected:    Maybe(u64), // zero is a real revision
	observed:    Maybe(u64),
}

library_route :: proc "contextless" (op: Library_Op, s: Library_Shape) -> Library_Route {
	if !s.well_formed || s.authority == .Invalid {return .Refuse}
	if (op == .Inspect || op == .Status) && s.authority != .Absent {return .Refuse}
	expected, fenced := s.expected.?
	if fenced && op != .Resume && op != .Rerun {return .Refuse}
	observed, seen := s.observed.?
	if fenced && seen && expected != observed {return .Refuse}
	switch op {
	case .Inspect: return .Inspect
	case .Run: return .Create
	case .Status: return .Status
	case .Resume: return .Resume
	case .Rerun: return .Derive
	}
	return .Refuse
}

library_mutates :: proc "contextless" (r: Library_Route) -> bool {
	return r == .Create || r == .Resume || r == .Derive
}

// Grant data without has_grant is a mixed request and is never ignored.
library_authority :: proc(has_grant: bool, grant: fr.Grant) -> Library_Authority {
	if !has_grant {
		if grant != (fr.Grant{}) {return .Invalid}
		return .Absent
	}
	g := grant
	if !fr.grant_valid(&g) {return .Invalid}
	return .Valid
}

@(private)
library_expected_ok :: proc "contextless" (expected: Maybe(u64)) -> bool {
	value, has := expected.?
	return !has || value <= rs.MAX_REVISION
}

library_create_shape :: proc(req: Create_Request) -> Library_Shape {
	ok := root_spelling_ok(req.root) && req.run_id != 0 && len(req.file) != 0 && no_nul(req.file) &&
		req.max_steps >= 1 && req.max_steps <= fr.MAX_BUDGET &&
		req.deadline_ms >= 1 && req.deadline_ms <= fr.MAX_DEADLINE_MS
	return {well_formed = ok, authority = library_authority(req.has_grant, req.grant)}
}

library_resume_shape :: proc(req: Resume_Request) -> Library_Shape {
	ok := root_spelling_ok(req.root) && req.run_id != 0 && library_expected_ok(req.expected_revision)
	return {well_formed = ok, authority = library_authority(req.has_grant, req.grant), expected = req.expected_revision}
}

library_derive_shape :: proc(req: Derive_Request, expected: Maybe(u64)) -> Library_Shape {
	ok := root_spelling_ok(req.root) && req.parent != 0 && req.child != 0 && req.parent != req.child &&
		len(req.step_id) != 0 && len(req.step_id) <= fr.MAX_PATH_BYTES && no_nul(req.step_id) &&
		library_expected_ok(expected)
	return {well_formed = ok, authority = library_authority(req.has_grant, req.grant), expected = expected}
}
