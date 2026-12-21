#+test
#+build darwin
package runhost

// Real-file tests for the monitored storage boundary. They drive the host
// APIs against an actual private host directory with fabricated journal
// digests. Live CLI runs and exact crash cuts belong to the next stage.

import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "core:sys/posix"
import "core:testing"

@(private)
Pg_Fixture :: struct {
	s:       Session,
	root_fd: i32,
	pol:     rc.Policy,
	header:  rs.Header,
	grant:   [32]u8,
	boot:    [16]u8,
	key:     rs.Key,
	field:   [32]u8,
	binding: [BINDING_BYTES]u8,
}

@(private)
pg_digest :: proc(n: u8) -> st.Digest {
	d: st.Digest
	d[0] = n
	d[1] = 0xaa
	return d
}

@(private)
pg_new :: proc(t: ^testing.T) -> ^Pg_Fixture {
	fx := new(Pg_Fixture)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-progress-XXXXXX")
	rfd, device, _, wr := walk_root(root)
	if wr != .None {
		testing.fail_now(t, "cannot open progress fixture root")
	}
	host, hr := make_host_dir(rfd, "h-0000000000000007")
	if hr != .None {
		testing.fail_now(t, "cannot create progress host directory")
	}
	pol, status := rp.request_policy(5, 1, 60000)
	testing.expect_value(t, status, rp.Pair_Status.Ok)
	fx.pol = pol
	fx.grant = sha256(transmute([]u8)string("grant"))
	fx.boot = [16]u8{0 = 1}
	fx.field = progress_binding_field(pol, fx.grant)
	fx.header = rs.Header{identity = {run_id = 7}, limit = 6, start_ms = 100, deadline_ms = 60000, stall_ms = pol.stall_ms}
	fx.header.identity.definition[0] = 1
	fx.header.identity.policy = policy_digest(
		fx.field, fx.boot, fx.header.limit, fx.header.start_ms, fx.header.deadline_ms, fx.header.stall_ms,
	)
	fx.binding, _ = build_binding_v4(fx.header, fx.boot, fx.field)
	fx.key = rs.Key{identity = fx.header.identity, ticket = {run_id = 7, serial = 1}, attempt = 1}
	fx.root_fd = rfd
	fx.s.a = context.allocator
	fx.s.root_fd = rfd
	fx.s.host_fd = host
	fx.s.device = device
	fx.s.header = fx.header
	return fx
}

@(private)
pg_free :: proc(fx: ^Pg_Fixture) {
	progress_release(&fx.s)
	close_fd(fx.s.host_fd)
	close_fd(fx.root_fd)
	free(fx)
}

// Stage the manifest and arm the session as a fresh create would.
@(private)
pg_arm :: proc(t: ^testing.T, fx: ^Pg_Fixture) {
	m, bytes, ok := progress_seal(fx.header, fx.pol, fx.grant)
	testing.expect(t, ok)
	testing.expect_value(t, progress_stage(&fx.s, bytes[:]), st.Reason.None)
	testing.expect(t, progress_arm(&fx.s, m, bytes[:], fx.pol))
}

@(private)
pg_reserve_record :: proc(fx: ^Pg_Fixture) -> rs.Record {
	r := rs.Record{identity = fx.header.identity, expected = 1, revision = 2, now_ms = 150, event = {op = .Reserve}, issued_count = 1}
	r.issued[0] = fx.key
	return r
}

@(private)
pg_poll_record :: proc(fx: ^Pg_Fixture, revision: u64) -> rs.Record {
	return rs.Record{identity = fx.header.identity, expected = revision - 1, revision = revision, now_ms = 100 + revision, event = {op = .Poll}}
}

// Publish the entry for `record` and simulate the acknowledged append.
@(private)
pg_append :: proc(t: ^testing.T, fx: ^Pg_Fixture, record: rs.Record, digest: ^st.Digest) {
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = record.now_ms}, record), st.Reason.None)
	d, ok := st.record_digest(fx.s.stamp.digest, record)
	testing.expect(t, ok)
	fx.s.stamp = {identity = fx.header.identity, revision = record.revision, digest = d}
	testing.expect_value(t, progress_post_append(&fx.s), st.Reason.None)
	digest^ = d
}

@(test)
binding_v4_roundtrip_and_isolation :: proc(t: ^testing.T) {
	pol, status := rp.request_policy(5, 1, 60000)
	testing.expect_value(t, status, rp.Pair_Status.Ok)
	grant := sha256(transmute([]u8)string("grant"))
	field := progress_binding_field(pol, grant)
	testing.expect(t, field != grant)
	boot := [16]u8{0 = 1}
	h := rs.Header{identity = {run_id = 7}, limit = 6, start_ms = 100, deadline_ms = 60000, stall_ms = pol.stall_ms}
	h.identity.definition[0] = 1
	h.identity.policy = policy_digest(field, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	b, ok := build_binding_v4(h, boot, field)
	testing.expect(t, ok && binding_is_v4(b[:]) && !binding_is_v2(b[:]) && !binding_is_v3(b[:]))
	dh, dboot, dfield, dok := decode_binding(b[:])
	testing.expect(t, dok && dh == h && dboot == boot && dfield == field)
	legacy, _ := build_binding(h, boot, grant)
	testing.expect(t, !binding_is_v4(legacy[:]))
	for i in 0 ..< BINDING_BYTES {
		bad := b
		bad[i] ~= 1
		_, _, _, accepted := decode_binding(bad[:])
		testing.expect(t, !accepted)
	}
	// Every input of the commitment matters.
	pol2, _ := rp.request_policy(6, 1, 60000)
	testing.expect(t, progress_binding_field(pol2, grant) != field)
	pol3, _ := rp.request_policy(5, 2, 60000)
	testing.expect(t, progress_binding_field(pol3, grant) != field)
	other := grant
	other[0] ~= 1
	testing.expect(t, progress_binding_field(pol, other) != field)
	testing.expect(t, progress_commitment(grant, rc.policy_digest(pol), st.MONITOR_MAX_REVISION - 1) != field)
	// The header identity commits the nonzero stall through the same field.
	testing.expect(t, policy_digest(field, boot, h.limit, h.start_ms, h.deadline_ms, 0) != h.identity.policy)
}

@(test)
progress_request_validity :: proc(t: ^testing.T) {
	base := Request{
		op = .Run, verb = "run", has_grant = true, deadline_ms = 60000, max_steps = 3,
		progress = {enabled = true, stall_s = 5, replacements = 1},
	}
	testing.expect(t, progress_request_valid(base))
	r := base
	r.has_grant = false
	testing.expect(t, !progress_request_valid(r))
	r = base
	r.allow_model = "alternate"
	testing.expect(t, !progress_request_valid(r))
	r = base
	r.profile_mode = true
	testing.expect(t, !progress_request_valid(r))
	r = base
	r.op = .Resume
	testing.expect(t, !progress_request_valid(r))
	r = base
	r.progress.stall_s = 0
	testing.expect(t, !progress_request_valid(r))
	r = base
	r.progress.stall_s = 60 // equals the root deadline
	testing.expect(t, !progress_request_valid(r))
	r = base
	r.progress.replacements = 33
	testing.expect(t, !progress_request_valid(r))
	r = base
	r.progress = {stall_s = 5}
	testing.expect(t, !progress_request_valid(r))
	r.progress = {}
	testing.expect(t, progress_request_valid(r))
}

@(test)
progress_manifest_open_checks_every_commitment :: proc(t: ^testing.T) {
	fx := pg_new(t)
	defer pg_free(fx)
	m, bytes, ok := progress_seal(fx.header, fx.pol, fx.grant)
	testing.expect(t, ok)
	testing.expect_value(t, progress_stage(&fx.s, bytes[:]), st.Reason.None)
	testing.expect_value(t, progress_open(&fx.s, fx.binding[:], fx.field), st.Reason.None)
	testing.expect(t, fx.s.progress_on && fx.s.mon.manifest == m && fx.s.mon.policy == fx.pol)
	// A second stage never replaces the sealed bytes.
	testing.expect_value(t, progress_stage(&fx.s, bytes[:]), st.Reason.Stale)
	// A manifest beside a legacy binding is a mixed generation.
	progress_release(&fx.s)
	legacy, _ := build_binding(fx.header, fx.boot, fx.grant)
	testing.expect_value(t, progress_open(&fx.s, legacy[:], fx.grant), st.Reason.Corrupt)
	testing.expect(t, !fx.s.progress_on && fx.s.mon == nil)
	// A field that is not the sealed commitment does not bind.
	wrong := fx.field
	wrong[0] ~= 1
	testing.expect_value(t, progress_open(&fx.s, fx.binding[:], wrong), st.Reason.Corrupt)
	// A header that drifted from the sealed one does not bind.
	fx.s.header.limit = 5
	testing.expect_value(t, progress_open(&fx.s, fx.binding[:], fx.field), st.Reason.Corrupt)
	testing.expect(t, !fx.s.progress_on && fx.s.mon == nil)
}

@(test)
progress_open_missing_legacy_and_tampered_manifests :: proc(t: ^testing.T) {
	// A monitored binding with no manifest fails closed.
	missing := pg_new(t)
	defer pg_free(missing)
	testing.expect_value(t, progress_open(&missing.s, missing.binding[:], missing.field), st.Reason.Missing)
	// A legacy binding with no manifest opens with no monitoring.
	legacy, _ := build_binding(missing.header, missing.boot, missing.grant)
	testing.expect_value(t, progress_open(&missing.s, legacy[:], missing.grant), st.Reason.None)
	testing.expect(t, !missing.s.progress_on && missing.s.mon == nil)
	// A manifest sealed for another grant does not reproduce the field.
	other := pg_new(t)
	defer pg_free(other)
	other_grant := sha256(transmute([]u8)string("another grant"))
	_, fbytes, fok := progress_seal(other.header, other.pol, other_grant)
	testing.expect(t, fok)
	testing.expect_value(t, progress_stage(&other.s, fbytes[:]), st.Reason.None)
	testing.expect_value(t, progress_open(&other.s, other.binding[:], other.field), st.Reason.Corrupt)
	// A damaged manifest is rejected before any field is used.
	damaged := pg_new(t)
	defer pg_free(damaged)
	_, dbytes, dok := progress_seal(damaged.header, damaged.pol, damaged.grant)
	testing.expect(t, dok)
	dbytes[20] ~= 1
	testing.expect_value(t, progress_stage(&damaged.s, dbytes[:]), st.Reason.None)
	testing.expect_value(t, progress_open(&damaged.s, damaged.binding[:], damaged.field), st.Reason.Corrupt)
	testing.expect(t, !damaged.s.progress_on)
}

@(test)
progress_publish_chain_reopen_and_restore :: proc(t: ^testing.T) {
	fx := pg_new(t)
	defer pg_free(fx)
	pg_arm(t, fx)
	d1 := pg_digest(1)
	fx.s.stamp = {identity = fx.header.identity, revision = 1, digest = d1}
	d2, d3: st.Digest
	pg_append(t, fx, pg_reserve_record(fx), &d2)
	testing.expect(t, fx.s.mon.chain.engine == 1 && fx.s.mon.cur.ready && fx.s.mon.key == fx.key)
	image := fx.s.mon.chain.image
	pg_append(t, fx, pg_poll_record(fx, 3), &d3)
	// A host-only record carries the engine and image forward unchanged.
	testing.expect(t, fx.s.mon.chain.engine == 1 && fx.s.mon.chain.image == image && fx.s.mon.chain.count == 2)

	digests: [st.MONITOR_MAX_REVISION + 1]st.Digest
	digests[1], digests[2], digests[3] = d1, d2, d3
	// A fresh open reconstructs the same chain and restores the head engine.
	progress_release(&fx.s)
	testing.expect_value(t, progress_open(&fx.s, fx.binding[:], fx.field), st.Reason.None)
	mon := fx.s.mon
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, mon, digests[:], 3), st.Reason.None)
	testing.expect(t, mon.chain.revision == 3 && mon.chain.engine == 1 && mon.chain.image == image && mon.key == fx.key)
	testing.expect_value(t, progress_restore_head(fx.s.host_fd, fx.s.device, fx.header, mon), st.Reason.None)
	testing.expect(t, mon.cur.ready && mon.cur.revision == 1 && mon.cur.head == 1 && mon.cur.policy == fx.pol)

	// Only the selected prefix counts. An earlier head still verifies.
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, mon, digests[:], 2), st.Reason.None)
	// A head with no entry is an interrupted publication.
	digests[4] = pg_digest(4)
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, mon, digests[:], 4), st.Reason.Incomplete)
	// A journal record that replaced the owner of an entry has no entry under
	// its own name, so the head is incomplete and nothing is selected by name.
	digests[4] = {}
	digests[3][5] ~= 1
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, mon, digests[:], 3), st.Reason.Incomplete)
	digests[3][5] ~= 1
	// An entry that sits under another record's name is a replacement.
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, mon, digests[:], 2), st.Reason.None)
	copied := st.Evidence{
		revision = 3, digest = d3, previous = mon.chain.commit, key = fx.key,
		engine_before = 1, engine_after = 1, engine_head = mon.chain.engine_head,
		image_size = mon.chain.image_size, image = mon.chain.image, sample_ms = 103,
	}
	cbytes, _ := st.evidence_encode(copied)
	other := pg_digest(77)
	nbuf: [PROGRESS_NAME_BYTES]u8
	cname := progress_evidence_name(&nbuf, 3, other)
	testing.expect_value(t, write_immutable(fx.s.host_fd, cname, cbytes[:], fx.s.device), st.Reason.None)
	digests[3] = other
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, mon, digests[:], 3), st.Reason.Stale)
	digests[3] = d3
	// The sealed revision bound is a hard limit on what is selected.
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, mon, digests[:], 600), st.Reason.Limit)
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, mon, digests[:], 3), st.Reason.None)
}

@(test)
progress_orphans_duplicates_and_stale_publications :: proc(t: ^testing.T) {
	fx := pg_new(t)
	defer pg_free(fx)
	pg_arm(t, fx)
	d1 := pg_digest(1)
	fx.s.stamp = {identity = fx.header.identity, revision = 1, digest = d1}
	d2: st.Digest
	pg_append(t, fx, pg_reserve_record(fx), &d2)

	// An entry published for a record that is never appended is an orphan.
	poll := pg_poll_record(fx, 3)
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = poll.now_ms}, poll), st.Reason.None)
	// The same decision again reuses the identical files.
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = poll.now_ms}, poll), st.Reason.None)
	// The same name with changed intent is a replacement and is rejected.
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = poll.now_ms, cancel = true}, poll), st.Reason.Corrupt)
	// A record that is not the next revision is a stale publication.
	stale := pg_poll_record(fx, 4)
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = stale.now_ms}, stale), st.Reason.Invalid)
	// An entry that does not extend the chain head is refused before any write.
	e := fx.s.mon.pending
	e.revision = 3
	e.previous = pg_digest(9)
	e.digest = pg_digest(3)
	testing.expect_value(t, progress_publish(&fx.s, e, nil), st.Reason.Corrupt)
	// Another record at the same revision wins. The orphan stays unselected.
	other := pg_poll_record(fx, 3)
	other.now_ms += 1
	d3: st.Digest
	pg_append(t, fx, other, &d3)

	digests: [st.MONITOR_MAX_REVISION + 1]st.Digest
	digests[1], digests[2], digests[3] = d1, d2, d3
	progress_release(&fx.s)
	testing.expect_value(t, progress_open(&fx.s, fx.binding[:], fx.field), st.Reason.None)
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, fx.s.mon, digests[:], 3), st.Reason.None)
	// Selection follows the journal alone. Had the orphan's record been the
	// committed one, its entry would be the one found under its own name.
	orphan, _ := st.record_digest(d2, poll)
	testing.expect(t, orphan != d3)
	digests[3] = orphan
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, fx.s.mon, digests[:], 3), st.Reason.None)
	digests[3] = pg_digest(78)
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, fx.s.mon, digests[:], 3), st.Reason.Incomplete)
}

@(test)
progress_image_tamper_and_loss :: proc(t: ^testing.T) {
	// Learn the deterministic image name from one run.
	probe := pg_new(t)
	defer pg_free(probe)
	pg_arm(t, probe)
	probe.s.stamp = {identity = probe.header.identity, revision = 1, digest = pg_digest(1)}
	d2: st.Digest
	pg_append(t, probe, pg_reserve_record(probe), &d2)
	image := probe.s.mon.chain.image
	nbuf: [PROGRESS_NAME_BYTES]u8
	name := progress_image_name(&nbuf, image)

	// Junk already sitting under the commitment's name is a replacement.
	forged := pg_new(t)
	defer pg_free(forged)
	pg_arm(t, forged)
	junk := make([]u8, probe.s.mon.chain.image_size)
	defer delete(junk)
	for i in 0 ..< len(junk) {
		junk[i] = 0x5a
	}
	testing.expect_value(t, write_immutable(forged.s.host_fd, name, junk, forged.s.device), st.Reason.None)
	forged.s.stamp = {identity = forged.header.identity, revision = 1, digest = pg_digest(1)}
	testing.expect_value(t, progress_pre_append(&forged.s, {now_ms = 150}, pg_reserve_record(forged)), st.Reason.Corrupt)

	// A lost image makes the selected head incomplete.
	digests: [st.MONITOR_MAX_REVISION + 1]st.Digest
	digests[1], digests[2] = pg_digest(1), d2
	progress_release(&probe.s)
	testing.expect_value(t, progress_open(&probe.s, probe.binding[:], probe.field), st.Reason.None)
	cbuf, _ := name_buffer(name)
	testing.expect(t, posix.unlinkat(posix.FD(probe.s.host_fd), cname_of(&cbuf), {}) == .OK)
	testing.expect_value(t, progress_load_chain(probe.s.host_fd, probe.s.device, probe.s.mon, digests[:], 2), st.Reason.Incomplete)
}

@(test)
progress_revision_bound_stops_admission :: proc(t: ^testing.T) {
	fx := pg_new(t)
	defer pg_free(fx)
	pg_arm(t, fx)
	max_rev := u64(fx.s.mon.manifest.max_revision)
	fx.s.mon.chain.revision = max_rev
	fx.s.stamp = {identity = fx.header.identity, revision = max_rev, digest = pg_digest(1)}
	record := pg_poll_record(fx, max_rev + 1)
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = record.now_ms}, record), st.Reason.Limit)
	testing.expect(t, !st.chain_admits(fx.s.mon.chain, 0))
}
