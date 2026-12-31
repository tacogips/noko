package main

import "core:sys/posix"
import auth "../../../../odin/connectors/auth"
import journal "../../../../odin/connectors/intentstore"
import sa "../../../../odin/connectors/socialauth"
import spec "../../../../odin/connectors/x/spec"

_ :: posix
_ :: auth
_ :: sa
_ :: spec

when journal.RACE_AUDIT {
	@(private)
	race_create_post_policy :: proc(rights: []sa.Right, targets, roots: []string) -> sa.Policy {
		return fixture_account_policy("xw", .X_Writer, rights, targets, roots, .X, .Bearer)
	}

	@(private)
	race_drop_create_post_right :: proc(env: ^sa.Env, pin, session: posix.FD) -> string {
		if !race_pin_matches(pin, session) {return "fixture race directory pin"}
		// Account writes use the private store descriptor. Match it to the
		// credentials child of the inherited pin before touching any account.
		pinned, opened: posix.stat_t
		if posix.fstatat(pin, "credentials", &pinned, {.SYMLINK_NOFOLLOW}) != .OK ||
		   posix.fstat(posix.FD(env.store.dir), &opened) != .OK ||
		   pinned.st_dev != opened.st_dev || pinned.st_ino != opened.st_ino {
			return "fixture race credentials pin"
		}

		rights := [1]sa.Right{{sa.Operation(spec.ID.create_post), "create_post"}}
		targets, roots := [1]string{""}, [1]string{""}
		policy := race_create_post_policy(rights[:], targets[:], roots[:])
		expected, encoded := sa.policy_encode(policy, env.catalog)
		if encoded != .Ok {return "encode fixture race writer policy"}
		defer delete(expected)
		before, observed := sa.observe(env, policy.profile, policy.account)
		defer auth.summary_destroy(&before)
		if observed != .Ok || before.state != .Active || before.generation == 0 || before.login == {} ||
		   before.policy != expected || before.expires_at != fixture_now + 1000 {
			return "observe exact synthetic race writer"
		}

		// Policies require a right. Delete needs a post ID, so it cannot
		// use the unchanged empty target selector.
		rights[0] = {sa.Operation(spec.ID.delete_post), "delete_post"}
		return login_fixture_account(env, policy, false, {before.state, before.generation, before.login})
	}
}
