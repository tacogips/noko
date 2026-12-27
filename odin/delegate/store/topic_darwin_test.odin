#+build darwin
#+test
package delegatestore

import delegate "../"
import tp "../../topics"
import ts "../../topics/store"
import wb "../../workboard"
import "core:sys/posix"
import "core:testing"

@(private)
guard_topic :: proc(name := "topic:general") -> tp.Topic_ID {
	id, _ := wb.topic_make(name)
	return id
}

@(private)
Guard_Probe :: struct {
	fd: i32,
	revoked: bool,
	probe_insert: bool,
	edit_in_insert, edit_in_start: tp.Reason,
	starts: int,
	writer: ^Store,
	admissions: int,
	released: Status,
}

@(private)
guard_scope :: proc(t: ^testing.T, probe: ^Guard_Probe, f, policy: Fixture, bot: tp.MainBot_ID = 1) -> Topic_Scope {
	a, b: posix.stat_t
	testing.expect(t, posix.fstat(posix.FD(f.fd), &a) == .OK)
	testing.expect(t, posix.fstat(posix.FD(policy.fd), &b) == .OK)
	probe.fd = policy.fd
	return {
		dir = policy.fd, app = {u64(u32(a.st_dev)), u64(a.st_ino)},
		directory = {u64(u32(b.st_dev)), u64(b.st_ino)}, bot = bot, data = probe,
		check_names = proc(data: rawptr) -> delegate.Topic_Reason {return .Allowed},
		check_grant = proc(data: rawptr, r: Record, l: Launch, grant: Launch_Grant) -> bool {
			p := (^Guard_Probe)(data)
			if p.writer != nil {
				p.admissions += 1
				if p.admissions == 2 {_, p.released = execute(p.writer.db, "ROLLBACK")}
			}
			if p.probe_insert {
				p.edit_in_insert = ts.apply_default(p.fd, 1, guard_topic(), tp.Pause{}).reason
			}
			return !p.revoked
		},
	}
}

@(private)
guard_start :: proc(data: rawptr, grant: Launch_Grant) -> delegate.Topic_Reason {
	p := (^Guard_Probe)(data)
	p.starts += 1
	p.edit_in_start = ts.apply_default(p.fd, 1, guard_topic(), tp.Pause{}).reason
	return .Allowed
}

@(private)
policy_fixture :: proc(t: ^testing.T) -> Fixture {
	f := fixture(t)
	testing.expect(t, posix.fchmod(posix.FD(f.fd), transmute(posix.mode_t)u16(0o700)) == .OK)
	return f
}

@(private)
check_topic_start_fences :: proc(t: ^testing.T, s: ^Store, f: Fixture) {
	policy := policy_fixture(t)
	defer done(&policy)
	testing.expect_value(t, ts.seed_default(policy.fd, 1), tp.Reason.None)
	probe := Guard_Probe{probe_insert = true}
	scope := guard_scope(t, &probe, f, policy)
	id := guard_topic()
	l := Launch{"do", "/x", "/h"}
	direct := sample("direct", "/w")
	_, raw, accepted := authorized_insert(s, scope, direct, l, .Starting, {mode = .Direct, explicit = true})
	testing.expect_value(t, accepted.reason, delegate.Topic_Reason.Allowed)
	testing.expect_value(t, probe.edit_in_insert, tp.Reason.Busy)
	probe.probe_insert = false
	testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Pause{}).reason, tp.Reason.None)
	denied := authorized_start(s, scope, direct, l, raw, &probe, guard_start)
	testing.expectf(t, probe.starts == 0, "direct final fence callback count: %d after pause", probe.starts)
	testing.expect_value(t, denied.reason, delegate.Topic_Reason.Stale)
	testing.expect_value(t, denied.observed.life, tp.Lifecycle.Paused)
	testing.expect_value(t, denied.observed.binding.revision, u64(2))
	_, _, refused := authorized_insert(s, scope, sample("refused", "/w"), l, .Starting, {mode = .Direct, explicit = true})
	testing.expect_value(t, refused.reason, delegate.Topic_Reason.Inactive)
	_, missing := get(s, "refused")
	testing.expect_value(t, missing, Status.Not_Found)
	testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Resume{}).reason, tp.Reason.None)
	denied = authorized_start(s, scope, direct, l, raw, &probe, guard_start)
	testing.expect_value(t, denied.reason, delegate.Topic_Reason.Stale)
	testing.expect_value(t, denied.observed.life, tp.Lifecycle.Active)

	queued := sample("queued", "/w")
	_, raw, accepted = authorized_insert(s, scope, queued, l, .Queued, {mode = .Hosted, explicit = true})
	testing.expect_value(t, accepted.reason, delegate.Topic_Reason.Allowed)
	probe.probe_insert = true
	starting, launch, selected, claimed := authorized_claim(s, scope, queued.id, 123)
	testing.expect_value(t, claimed.reason, delegate.Topic_Reason.Allowed)
	testing.expect_value(t, probe.edit_in_insert, tp.Reason.Busy)
	testing.expect(t, raw == selected && selected != "")
	probe.probe_insert = false
	testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Pause{}).reason, tp.Reason.None)
	before := probe.starts
	denied = authorized_start(s, scope, starting, launch, selected, &probe, guard_start)
	testing.expectf(t, probe.starts == before, "claim final fence callback count: %d after pause", probe.starts - before)
	testing.expect_value(t, denied.reason, delegate.Topic_Reason.Stale)

	testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Resume{}).reason, tp.Reason.None)
	fresh := sample("fresh", "/w")
	_, raw, accepted = authorized_insert(s, scope, fresh, l, .Starting, {mode = .Direct, explicit = true})
	testing.expect_value(t, accepted.reason, delegate.Topic_Reason.Allowed)
	fresh_result := authorized_start(s, scope, fresh, l, raw, &probe, guard_start)
	testing.expect_value(t, fresh_result.reason, delegate.Topic_Reason.Allowed)
	testing.expect_value(t, probe.starts, before + 1)
	testing.expect_value(t, probe.edit_in_start, tp.Reason.Busy)
	testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Pause{}).reason, tp.Reason.None)
	testing.expect_value(t, probe.starts, before + 1)

	testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Resume{}).reason, tp.Reason.None)
	writer, opened := open(f.fd, f.path, .Write)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer close(&writer)
	if !testing.expect_value(t, begin(&writer), Status.Ok) {return}
	probe.writer = &writer
	probe.released = .Io
	// Release the competing transaction only when admission checks the
	// grant a second time. The first SQLite reservation must return Busy.
	contended := sample("contended", "/w")
	_, raw, accepted = authorized_insert(s, scope, contended, l, .Queued, {mode = .Hosted, explicit = true})
	probe.writer = nil
	testing.expect_value(t, probe.admissions, 2)
	testing.expect_value(t, probe.released, Status.Ok)
	testing.expect_value(t, accepted.reason, delegate.Topic_Reason.Allowed)
	evidence, got := read_grant(s, contended.id)
	testing.expect(t, got == .Ok && raw == evidence && len(raw) > 0)
	row, found := get(s, contended.id)
	testing.expect(t, found == .Ok && row.state == .Queued)
}

@(private)
check_topic_withdrawals :: proc(t: ^testing.T, s: ^Store, f: Fixture) {
	policy := policy_fixture(t)
	defer done(&policy)
	other := policy_fixture(t)
	defer done(&other)
	probe: Guard_Probe
	scope := guard_scope(t, &probe, f, policy)
	grant := Launch_Grant{mode = .Detached, explicit = true}
	l := Launch{"do", "/x", "/h"}
	id := guard_topic()
	r := sample("pristine", "/w")
	_, _, accepted := authorized_insert(s, scope, r, l, .Queued, grant)
	testing.expect_value(t, accepted.observed.binding.mode, delegate.Topic_Mode.Pristine)
	testing.expect_value(t, ts.seed_default(policy.fd, 1), tp.Reason.None)
	_, _, _, refused := authorized_claim(s, scope, r.id, 123)
	testing.expect(t, refused.withdrawn && refused.reason == .Stale)
	testing.expect_value(t, ts.seed_default(other.fd, 1), tp.Reason.None)

	for name in ([]string{"owner", "bot", "legacy", "malformed", "changed", "revoked", "paused", "cancelled", "busy"}) {
		r = sample(name, "/w")
		if name == "legacy" {
			_, status := insert(s, r, l, .Queued)
			testing.expect_value(t, status, Status.Ok)
		} else {
			_, _, accepted = authorized_insert(s, scope, r, l, .Queued, grant)
			testing.expect_value(t, accepted.reason, delegate.Topic_Reason.Allowed)
		}
		expected: delegate.Topic_Reason = .Invalid_Grant
		current := scope
		held := false
		switch name {
		case "owner":
			current = guard_scope(t, &probe, f, other)
			expected = .Wrong_Owner
		case "bot":
			current.bot = 2
			expected = .Wrong_Owner
		case "malformed":
			_, status := execute(s.db, "UPDATE launch_evidence SET grant=x'00' WHERE id=?", r.id)
			testing.expect_value(t, status, Status.Ok)
		case "changed":
			_, status := execute(s.db, "UPDATE drones SET agent=999 WHERE id=?", r.id)
			testing.expect_value(t, status, Status.Ok)
		case "revoked": probe.revoked = true
		case "paused":
			testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Pause{}).reason, tp.Reason.None)
			expected = .Stale
		case "cancelled":
			_, status := request_cancel(s, r.id)
			testing.expect_value(t, status, Status.Ok)
		case "busy":
			held, _ = flock_retry(posix.FD(policy.fd), LOCK_EX | LOCK_NB)
			testing.expect(t, held)
			expected = .Busy
		}
		_, _, _, got := authorized_claim(s, current, r.id, 123)
		if held {_ = flock(i32(policy.fd), 8)}
		probe.revoked = false
		record, _ := get(s, r.id)
		switch name {
		case "cancelled":
			testing.expect(t, got.status == .Stale && record.reason == "cancelled")
		case "busy":
			testing.expect(t, !got.withdrawn && got.reason == .Busy && record.state == .Queued)
		case:
			testing.expectf(t, got.withdrawn && got.reason == expected && record.state == .Cancelled,
				"%s refusal: %v, %v", name, got, record.state)
		}
		if name == "paused" {
			testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Resume{}).reason, tp.Reason.None)
		}
	}
	absent := sample("missing", "/w")
	absent.topic = "topic:absent"
	_, _, accepted = authorized_insert(s, scope, absent, l, .Queued, grant)
	testing.expect_value(t, accepted.reason, delegate.Topic_Reason.Missing)

	// Failing the evidence write after the ordinary row write must roll back both.
	_, trigger := execute(s.db, "CREATE TEMP TRIGGER fail_grant BEFORE INSERT ON launch_evidence " +
		"BEGIN SELECT RAISE(ABORT,'fixture persistence refusal'); END")
	testing.expect_value(t, trigger, Status.Ok)
	retry := sample("retry", "/w")
	_, _, accepted = authorized_insert(s, scope, retry, l, .Queued, grant)
	testing.expect(t, accepted.status == .Io && accepted.reason == .Unavailable && !accepted.transitioned)
	_, row_status := get(s, retry.id)
	_, evidence_status := read_grant(s, retry.id)
	testing.expect(t, row_status == .Not_Found && evidence_status == .Not_Found)
	_, dropped := execute(s.db, "DROP TRIGGER fail_grant")
	testing.expect_value(t, dropped, Status.Ok)
	_, _, accepted = authorized_insert(s, scope, retry, l, .Queued, grant)
	testing.expect_value(t, accepted.reason, delegate.Topic_Reason.Allowed)
	// An Active-to-Active edit also fences the captured revision.
	testing.expect_value(t, ts.apply_default(policy.fd, 1, id, tp.Rename{title = "renamed"}).reason, tp.Reason.None)
	_, _, _, stale := authorized_claim(s, scope, retry.id, 123)
	testing.expect(t, stale.withdrawn && stale.reason == .Stale && stale.observed.life == .Active)

}

@(private)
check_launch_schema_upgrade :: proc(t: ^testing.T) {
	f := fixture(t)
	defer done(&f)
	s, opened := open(f.fd, f.path, .Create)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	_, inserted := insert(&s, sample("old", "/w"), {"do", "/x", ""}, .Queued)
	testing.expect_value(t, inserted, Status.Ok)
	_, downgraded := execute(s.db, "PRAGMA user_version=1")
	testing.expect_value(t, downgraded, Status.Ok)
	close(&s)
	// The duplicate evidence table is a failed migration. Identity must
	// still be v1 on a subsequent connection and cancellation must work.
	legacy_host: Lock
	testing.expect_value(t, lock_acquire(&legacy_host, f.fd, HOST_LOCK, true), Lock_State.Free)
	_, busy := open(f.fd, f.path, .Create)
	testing.expect_value(t, busy, Status.Busy)
	lock_release(&legacy_host)
	_, rejected := open(f.fd, f.path, .Create)
	testing.expect_value(t, rejected, Status.Io)
	v1, readable := open(f.fd, f.path, .Write)
	if !testing.expect_value(t, readable, Status.Ok) {return}
	testing.expect_value(t, v1.version, i64(1))
	state, cancelled := request_cancel(&v1, "old")
	testing.expect(t, cancelled == .Ok && state == .Cancelled)
	_, dropped := execute(v1.db, "DROP TABLE launch_evidence")
	testing.expect_value(t, dropped, Status.Ok)
	close(&v1)
	v2, upgraded := open(f.fd, f.path, .Create)
	if !testing.expect_value(t, upgraded, Status.Ok) {return}
	defer close(&v2)
	testing.expect_value(t, v2.version, i64(2))
	_, missing := read_grant(&v2, "old")
	testing.expect_value(t, missing, Status.Not_Found)
}
