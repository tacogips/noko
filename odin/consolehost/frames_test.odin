#+test
package consolehost

import "core:strings"
import "core:testing"

@(private = "file")
BEARER :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

@(private = "file")
GRANT :: "noko-console-grant-v1\nscope\tconsole-read\nprofile\tlocal\ngeneration\t3\nrun\t7\nbearer\t" + BEARER +
	"\ninventory\t1\nrevision\t0\ninstance\tone\tw\tsrc\tdirectory\t0\t1\tOne\nenv\tTOKEN\nrequired\tTOKEN\nrequired\tOTHER\n"

@(private = "file")
REPLY :: "noko-console-inventory-v1\nrequest\tlocal\t0\t3\t2\t7\nbinding\tone\tw\tsrc\nreceipt\t4\t" + BEARER +
	"\t\noperations\trun\nworkflow\tsrc\tFlow\tw\tlocal\tdirectory\tstart\t\t0\nstep\tstart\tseed\t\ntransition\tstart\tstart\t\t\n" +
	"node\tseed\tliteral\t\t\nrun\tone\tw\trunning\tstart\t2026-12-01T00:00:00Z\nactive\tstart\nruns_truncated\t0\nworkflows_truncated\t1\n"

@(private = "file")
edited :: proc(text, old, new: string) -> string {
	out, _ := strings.replace(text, old, new, 1, context.temp_allocator)
	return out
}

@(test)
launch_frame_is_typed_and_exact :: proc(t: ^testing.T) {
	launch := new(Launch)
	defer free(launch)
	testing.expect(t, launch_decode(GRANT, launch))
	testing.expect_value(t, launch.grant.profile, "local")
	testing.expect_value(t, launch.grant.run_id, u64(7))
	testing.expect_value(t, launch.definition.name, "One")
	testing.expect_value(t, len(launch.definition.env), 1)
	testing.expect_value(t, len(launch.definition.required), 2)
	testing.expect(t, launch.inventory && launch.metadata.enabled_at_launch && !launch.metadata.is_default)
	whole := string(GRANT)
	bad := []string{
		"", BEARER + "\n", GRANT + "env\tLATE\n", GRANT + "\n", whole[:len(whole) - 1],
		edited(GRANT, "console-read", "session-read"),
		edited(GRANT, "generation\t3", "generation\t03"),
		edited(GRANT, "bearer\ta", "bearer\tA"),
		edited(GRANT, "inventory\t1", "inventory\t2"),
		edited(GRANT, "revision\t0", "revision\t2147483648"),
		edited(GRANT, "directory", "archive"),
		edited(GRANT, "env\tTOKEN", "env\tTOKEN\tsecret-value"),
		edited(GRANT, "env\tTOKEN", "value\tsecret-value"),
		edited(GRANT, "run\t7\n", "run\t7\nrun\t7\n"),
	}
	for text, i in bad {
		testing.expectf(t, !launch_decode(text, launch), "accepted case %d", i)
	}
	many := strings.concatenate({GRANT, strings.repeat("required\tX\n", 31, context.temp_allocator)}, context.temp_allocator)
	testing.expect(t, !launch_decode(many, launch))
}

@(test)
inventory_frame_is_typed_and_capacity_bounded :: proc(t: ^testing.T) {
	out := new(Projection)
	defer free(out)
	testing.expect(t, inventory_decode(REPLY, out))
	inv := out.inventory
	testing.expect(t, inv.has_run && inv.has_receipt && inv.workflows_truncated && !inv.runs_truncated)
	testing.expect_value(t, len(inv.workflow.steps), 1)
	testing.expect_value(t, len(inv.workflow.transitions), 1)
	testing.expect_value(t, len(inv.run.active), 1)
	testing.expect_value(t, inv.correlation.ordinal, u64(2))
	whole := string(REPLY)
	bad := []string{
		"", whole[:len(whole) - 3], REPLY + "x\n",
		edited(REPLY, "operations\trun", "operations\tnone"),
		edited(REPLY, "operations\trun", "operations\t"),
		edited(REPLY, "step\tstart\tseed\t\n", "extra\tsecret-value\n"),
		edited(REPLY, "runs_truncated\t0\n", ""),
		edited(REPLY, "request\tlocal\t0\t3\t2\t7", "request\tlocal\t0\t3\t02\t7"),
	}
	for text, i in bad {
		testing.expectf(t, !inventory_decode(text, out), "accepted case %d", i)
	}
	over := edited(REPLY, "active\tstart\n", strings.repeat("active\tstart\n", 33, context.temp_allocator))
	testing.expect(t, !inventory_decode(over, out))
	huge := strings.concatenate({REPLY, strings.repeat("x", MAX_FRAME, context.temp_allocator)}, context.temp_allocator)
	testing.expect(t, !inventory_decode(huge, out))
}
