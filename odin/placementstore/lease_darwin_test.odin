#+test
package placementstore

import "core:testing"
import p "../placement"

@(private = "file")
new_control :: proc() -> Lease_Control {
	c := Lease_Control{
		identity = {{0 = 8}, 1, 2},
		authority = {{0 = 6}, {0 = 7}, 1, 3},
	}
	config := p.Lease_Config{
		realm = {0 = 1}, boot = {0 = 2}, peers = {{{0 = 'a'}, true}, {{0 = 'b'}, true}},
		policy = 7, policy_digest = {0 = 3}, image = {0 = 4}, attempt_cap = 2, charge_cap = 2,
	}
	_ = p.lease_step(&c.state, {kind = .Open, boot = config.boot, config = config, epoch = 1})
	return c
}

@(test)
control_transactions_fence_stale_writes_and_rollback_all_effects :: proc(t: ^testing.T) {
	db, e := lease_open(":memory:", .Create)
	testing.expect_value(t, e, Error.None)
	if e != .None {return}
	defer _ = lease_close(&db)
	testing.expect_value(t, lease_begin(&db, true), Error.None)
	c := new_control()
	testing.expect_value(t, lease_init_control(&db, &c), Error.None)
	testing.expect_value(t, lease_end(&db, true), Error.None)
	testing.expect_value(t, lease_begin(&db, true), Error.None)
	testing.expect_value(t, lease_load_control(&db, &c), Error.None)
	testing.expect_value(t, c.revision, i64(1))
	testing.expect_value(t, lease_save_control(&db, &c, 0), Error.Stale)
	peer := p.Lease_Evidence{peer = {0 = 'a'}, instance = {0 = 11}, session = {0 = 21},
		epoch = 1, policy = 7, policy_digest = {0 = 3}, image = {0 = 4}, native = true, capacity = 1}
	_ = p.lease_step(&c.state, {kind = .Join, evidence = peer, boot = c.state.config.boot})
	c.work = Lease_Work{id = {0 = 21}, origin_peer = peer.peer, name = {0 = 'a'}, head = {0 = '%'}, name_len = 1, head_len = 1}
	input, ok := lease_work_input(&c.work)
	testing.expect(t, ok)
	r := p.lease_step(&c.state, {kind = .Reserve, boot = c.state.config.boot,
		peer = peer.peer, input = input, native_consent = true})
	testing.expect_value(t, r.decision, p.Decision.Reserved)
	c.history[0] = {tuple = r.tuple, assign = true}
	testing.expect_value(t, lease_save_control(&db, &c, c.revision), Error.None)
	testing.expect_value(t, lease_end(&db, false), Error.None)
	testing.expect_value(t, lease_begin(&db, false), Error.None)
	testing.expect_value(t, lease_load_control(&db, &c), Error.None)
	testing.expect(t, c.revision == 1 && c.work.id == {} && c.history[0] == {} && c.state.batch.launches == 0)
	testing.expect_value(t, lease_end(&db, true), Error.None)
}

@(test)
control_version_and_corrupt_enrollment_are_distinct :: proc(t: ^testing.T) {
	db, e := lease_open(":memory:", .Create)
	testing.expect_value(t, e, Error.None)
	if e != .None {return}
	defer _ = lease_close(&db)
	testing.expect_value(t, lease_begin(&db, true), Error.None)
	c := new_control()
	testing.expect_value(t, lease_init_control(&db, &c), Error.None)
	testing.expect_value(t, lease_run(db.handle.db, "DELETE FROM connection WHERE idx=0"), Error.None)
	testing.expect_value(t, lease_load_control(&db, &c), Error.Corrupt)
	testing.expect_value(t, lease_run(db.handle.db, "UPDATE control SET version=99"), Error.None)
	testing.expect_value(t, lease_load_control(&db, &c), Error.Version)
	testing.expect_value(t, lease_end(&db, false), Error.None)
}

@(test)
peer_keeps_consumed_binding_and_rejects_restaging :: proc(t: ^testing.T) {
	db, e := lease_open(":memory:", .Create)
	testing.expect_value(t, e, Error.None)
	if e != .None {return}
	defer _ = lease_close(&db)
	state := Lease_Peer_Store{
		identity = {{0 = 9}, 1, 2}, realm = {0 = 1}, boot = {0 = 2},
		instance = {0 = 3}, id = {0 = 'a'},
	}
	testing.expect_value(t, lease_begin(&db, true), Error.None)
	testing.expect_value(t, lease_init_peer(&db, &state), Error.None)
	testing.expect_value(t, lease_end(&db, true), Error.None)
	state.high_water, state.epoch = 1, 1
	a := &state.attempts[0]
	a.phase, a.name, a.device, a.inode = .Consumed, {0 = 'a'}, 1, 9
	a.tuple = {
		binding = {epoch = 1, attempt = 1, gen = 1, deadline = 5000},
		realm = state.realm, peer = state.id, instance = state.instance, policy = 1,
		policy_digest = {0 = 5}, image = {0 = 6}, attempt_cap = 2, charge_cap = 2,
		input = {{0 = 3}, 1, 0, {0 = 5}, {0 = 6}},
	}
	testing.expect_value(t, lease_begin(&db, true), Error.None)
	testing.expect_value(t, lease_save_peer(&db, &state, 0), Error.None)
	testing.expect_value(t, lease_end(&db, true), Error.None)
	testing.expect_value(t, lease_begin(&db, true), Error.None)
	testing.expect_value(t, lease_load_peer(&db, &state), Error.None)
	testing.expect_value(t, a.phase, Lease_Peer_Phase.Consumed)
	a.phase = .Ready
	testing.expect_value(t, lease_save_peer(&db, &state, state.revision), Error.Corrupt)
	testing.expect_value(t, lease_end(&db, false), Error.None)
}
