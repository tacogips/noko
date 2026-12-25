#+test
package agentaccess

import "core:testing"

// T1. The expectations are typed from the slice decision, not from the code.
@(test)
test_resolve_table :: proc(t: ^testing.T) {
	omitted, ok := resolve("", false)
	testing.expect(t, ok)
	testing.expect_value(t, omitted, Access{.Danger_Full_Access, .Default})

	stated := [3]struct {
		text:  string,
		level: Level,
	}{{"read-only", .Read_Only}, {"workspace-write", .Workspace_Write}, {"danger-full-access", .Danger_Full_Access}}
	for row in stated {
		a, good := resolve(row.text, true)
		testing.expect(t, good)
		testing.expect_value(t, a, Access{row.level, .Stated})
		testing.expect_value(t, name(row.level), row.text)
	}
	for bad in ([]string{"", "no-tools", "readOnly", "READ-ONLY", "read-only ", " read-only", "full"}) {
		a, good := resolve(bad, true)
		testing.expect(t, !good, bad)
		testing.expect_value(t, a, Access{})
	}
}

@(test)
test_zero_is_locked_and_legacy :: proc(t: ^testing.T) {
	zero: Access
	testing.expect_value(t, zero.level, Level.Locked)
	testing.expect_value(t, zero.source, Source.None)
	testing.expect_value(t, legacy(), Access{.Locked, .Legacy})
	testing.expect_value(t, name(.Locked), "no-tools")
	testing.expect_value(t, name(Level(200)), "")
	testing.expect_value(t, source_name(.Legacy), "legacy")
}
