#+test
package quotaquery_consumer

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import q "../../agentquota"
import query ".."

@(test)
bounded_native_output_and_exit_codes :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	clock := Clock{origin = time.tick_now(), mono = 1, utc = 1000}
	owner: query.Owner
	assert(query.init(&owner, 9, {&clock, sample}) == .Ok)
	defer query.stop(&owner)

	doc :: `{"allowance":{"window":{"usedPercent":0}}}`
	tail_cases := [?]struct {
		bytes, status: int,
		code: q.Code,
	}{
		{65_536, 0, .Ok},
		{65_537, 0, .Oversize},
		{len(doc), 10, .Missing_Auth},
		{len(doc), 11, .Unauthorized},
		{len(doc), 12, .Rate_Limited},
		{len(doc), 13, .Unsupported},
		{len(doc), 14, .Temporary},
	}
	for c, i in tail_cases {
		exe := fixture(t, root, fmt.tprintf("bytes-%d", i), "muse", "allowance",
			fmt.tprintf("printf '%%s' '%s'; printf '%%*s' %d ''; exit %d", doc, c.bytes - len(doc), c.status))
		b := binding("blue", .Muse, .Allowance, root, exe, 1, u64(i+1))
		p := select(t, &owner, &b)
		o := query.supervise(&owner, p, {check = live}, context.allocator)
		testing.expect_value(t, o.code, c.code)
		testing.expect_value(t, o.cleanup, q.Cleanup{})
		r := query.publish(&owner, p, o, fence(p))
		testing.expect_value(t, r.code, c.code)
		if c.code != .Ok { testing.expect_value(t, r.snapshot, q.Snapshot{}) }
	}

	exe := fixture(t, root, "bad-utf8", "muse", "allowance", `printf '\377'`)
	b := binding("blue", .Muse, .Allowance, root, exe, 1, 99)
	p := select(t, &owner, &b)
	o := query.acquire(&owner, p)
	testing.expect_value(t, query.publish(&owner, p, o, fence(p)), query.Result{code = .Malformed})
}

Admission_Clock :: struct {
	clock: ^Clock,
	calls: int,
	stop: q.Code,
}

admission_observer :: proc(ctx: rawptr, _: query.Poll) -> q.Code {
	a := (^Admission_Clock)(ctx)
	a.calls += 1
	if a.calls == 2 {
		sync.atomic_store(&a.clock.mono, 50)
		return a.stop
	}
	return .Ok
}

@(test)
host_prelaunch_stop_and_expiry_never_spawn :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	exe := fixture(t, root, "never", "muse", "allowance", `printf '%s' '{"allowance":{"window":{"usedPercent":0}}}'`)
	missing := fmt.tprintf("%s/missing", root)
	for candidate in ([2]string{exe, missing}) {
		for cause in ([2]q.Code{.Ok, .Cancelled}) {
			clock := Clock{mono = 1, utc = 100}
			owner: query.Owner
			assert(query.init(&owner, 10, {&clock, sample}) == .Ok)
			b := binding("blue", .Muse, .Allowance, root, candidate, 1, 1)
			b.expiry_ms = 50
			p := select(t, &owner, &b)
			a := Admission_Clock{clock = &clock, stop = cause}
			o := query.supervise(&owner, p, {&a, admission_observer}, context.allocator)
			testing.expect_value(t, o, q.Outcome{code = .Expired_Grant if cause == .Ok else cause})
			testing.expect_value(t, a.calls, 2)
			testing.expect(t, !os.exists(marker(root, "never")))
			query.stop(&owner)
			query.drain(&owner)
		}
	}
}
