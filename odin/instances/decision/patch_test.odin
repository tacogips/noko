#+test
package instancedecision

import "core:testing"

@(private = "file")
value_of :: proc(env: ^Env, name: string) -> (string, bool) {
	at := 0
	for {
		entry, ok := env_next(env, &at)
		if !ok { return "", false }
		if entry.name == name { return entry.value, true }
	}
}

@(test)
environment_merge_keeps_omitted_names :: proc(t: ^testing.T) {
	empty, first, second: Env
	testing.expect(t, env_merge(&empty, {{"_B", "two"}, {"A", "one"}}, &first))
	testing.expect(t, env_merge(&first, {{"_B", "changed"}, {"C", ""}}, &second))
	testing.expect_value(t, second.count, 3)
	a, a_ok := value_of(&second, "A")
	b, b_ok := value_of(&second, "_B")
	c, c_ok := value_of(&second, "C")
	testing.expect(t, a_ok && a == "one" && b_ok && b == "changed" && c_ok && c == "")
	loaded: Env
	testing.expect(t, env_load(second.b[:second.used], &loaded) && loaded == second)
}

@(test)
environment_refusals_return_nothing :: proc(t: ^testing.T) {
	empty, out: Env
	for bad in ([]string{"", "1A", "A-B", "A=B", "é"}) {
		testing.expect(t, !env_merge(&empty, {{bad, "v"}}, &out) && out.used == 0)
	}
	testing.expect(t, !env_merge(&empty, {{"A", "1"}, {"A", "2"}}, &out))
	testing.expect(t, !env_merge(&empty, {{"A", "x\x00y"}}, &out))
	big: [ENV_BYTES]u8
	for &b in big { b = 'v' }
	testing.expect(t, !env_merge(&empty, {{"A", string(big[:])}}, &out) && out.used == 0)
	testing.expect(t, env_merge(&empty, {{"A", string(big[:ENV_BYTES - 3])}}, &out))
	bad_image := "B\x00v\x00A\x00v\x00"
	testing.expect(t, !env_load(transmute([]u8)bad_image, &out))
}

@(test)
amend_refuses_rebinding_before_merging :: proc(t: ^testing.T) {
	prior, out: Env
	testing.expect_value(t, amend(&prior, {}, .Auto, false, .User, true, &out), Amend_Result.None)
	testing.expect_value(t, amend(&prior, {}, .Auto, true, .Auto, true, &out), Amend_Result.None)
	testing.expect_value(t, amend(&prior, {}, .Auto, true, .User, true, &out), Amend_Result.Rebinding)
	testing.expect_value(t, amend(&prior, {}, .Auto, false, .Auto, false, &out), Amend_Result.Rebinding)
	testing.expect_value(t, keep_or(1, 2, true), 1)
	testing.expect_value(t, keep_or(1, 2, false), 2)
}
