#+test
package consolehost

import "core:strings"
import "core:testing"

@(private = "file")
BEARER :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
@(private = "file")
DIGEST :: "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"

@(private = "file")
GRANT :: "noko-console-grant-v2\nscope\tconsole-read\nprofile\tlocal\ngeneration\t3\nrun\t7\nbearer\t" + BEARER +
	"\ntarget\tuser\nhistories\t1\n"

@(test)
version_two_grant_needs_an_exact_bounded_allowlist :: proc(t: ^testing.T) {
	out: Launch_V2
	testing.expect(t, launch_v2_decode(GRANT, &out) && len(launch_allow(&out)) == 0)
	testing.expect(t, launch_v2_decode(GRANT + "allow\ta\nallow\tb\n", &out) && len(launch_allow(&out)) == 2)
	testing.expect(t, is_launch_v2(GRANT) && !is_launch_v2("noko-console-grant-v1\n"))
	for bad in ([]string{GRANT + "allow\ta\nallow\ta\n", GRANT + "allow\t*\n", GRANT + "extra\t1\n", "noko-console-grant-v2\n"}) {
		testing.expect(t, !launch_v2_decode(bad, &out))
	}
	many := strings.builder_make(context.temp_allocator)
	strings.write_string(&many, GRANT)
	for i in 0 ..= 32 {
		strings.write_string(&many, "allow\tk")
		strings.write_int(&many, i)
		strings.write_byte(&many, '\n')
	}
	testing.expect(t, !launch_v2_decode(strings.to_string(many), &out))
}

@(test)
version_two_reply_decodes_in_one_fixed_order :: proc(t: ^testing.T) {
	head :: "noko-console-inventory-v2\nrequest\tlocal\tuser\t3\t1\toverview\n"
	load :: "publication\tload\t2\nmember\ta\t1\tuser\t" + DIGEST + "\t" + DIGEST +
		"\nmeta\ta\tsrc\tdirectory\t0\t1\ncontroller\ta\ta\tself\n"
	evidence :: "sample\tb\t5\t1\t0\t2\t0\t0\nsource\ta\tFlow\t\nrun\ta\t4\t1\trunning\t\t2026-12-01T00:00:00Z\nactive\ts\ntruncated\t0\t1\n"
	out: Reply_V2
	testing.expect(t, inventory_v2_decode(head + load + evidence, &out))
	testing.expect(t, out.load && out.revision == 2 && out.operation == .Overview)
	testing.expect(t, out.n_members == 1 && out.controllers[0].owner == 0 && out.samples[0].owner == 5)
	testing.expect(t, out.n_runs == 1 && out.runs[0].actives == 1 && !out.runs_truncated && out.workflows_truncated)
	// A reuse never carries membership.
	members :: "member\ta\t1\tuser\t" + DIGEST + "\t" + DIGEST + "\n"
	for bad in ([]string{
		head + load + "truncated\t0\t0\nx\t1\n",
		head + "publication\treuse\t2\n" + members + "truncated\t0\t0\n",
		head + load,
		"noko-console-inventory-v2\nrequest\tlocal\tuser\t3\t1\twrite\npublication\treuse\t1\n",
	}) {
		testing.expect(t, !inventory_v2_decode(bad, &out))
	}
}
