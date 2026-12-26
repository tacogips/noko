#+test
package stepgrant

// Expected digests are the literals of docs/migration/noko-step-union.md section
// 12, computed there by an encoder that shares nothing with this package.

import "core:slice"
import "core:testing"

AGENT_VALUE :: Agent{executable = "/bin/agent", working_dir = "/w", home = "/h", model = "m"}

ACME_TARGET :: "48d58b21dbbee7ceb8b98cb497da100e8793e7f00eed66ade8d7d797ca7653f7"
MAIL_TARGET :: "cfea63804bf60d578f233295a345d9a49f52a114189ccdf24841bb74a1f739fc"

@(private="file")
nibble :: proc(c: u8) -> u8 {
	return c - '0' if c <= '9' else c - 'a' + 10
}

@(private="file")
from_hex :: proc(s: string) -> (out: [32]u8) {
	for i in 0 ..< 32 {out[i] = nibble(s[2 * i]) << 4 | nibble(s[2 * i + 1])}
	return
}

// The sample data of section 12 for every authority in `given`.
@(private="file")
sample :: proc(given: Needs, allowances: []Allowance, targets: [][32]u8) -> Grant {
	g := Grant{given = given}
	if .Agent in given {g.agent = AGENT_VALUE}
	if .Command in given {g.command_dir = "/c"}
	if .Records in given {
		g.records_dir = "/st"
		g.allowances = allowances
	}
	if .Plugin in given {
		g.plugin_dir = "/p"
		g.targets = targets
	}
	if .Container in given {g.endpoint = "unix:///a.sock"}
	if .Git in given {g.repo = "/r"}
	return g
}

@(private="file")
Vector :: struct {
	given: Needs,
	seal:  string,
}

@(test)
section_twelve_vectors :: proc(t: ^testing.T) {
	a1, a2, t1, t2 := Allowance{0, "a"}, Allowance{1, "b"}, from_hex(ACME_TARGET), from_hex(MAIL_TARGET)
	allowances := []Allowance{a1, a2}
	targets := []([32]u8){t1, t2}
	testing.expect_value(t, sort_targets(targets), 2)
	push := Needs{.Git, .Git_Push}
	vectors := []Vector {
		{{}, "6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d"},
		{{.Agent}, "6776046fe4b19dba890deb6542772f2f9f0a54d6845a3cb5e20ea84004845d23"},
		{{.Agent, .Command}, "3c624cd8619e4c9d97560f813b5e2b6a52da36587f6828300a8f6a0812c3830d"},
		{{.Agent, .Records}, "561c58622ad393d6269b490a049bc3aa38f9a10fbf4eaf3340abfe7323ab1118"},
		{{.Agent, .Plugin}, "04117dbfdea301847f48f1762eea3e398e03fc3e6bc1a209f76e1ca04784892b"},
		{{.Agent, .Container}, "afd2d05faa51f733b5f93c702cb2517d488868afc60d30db85702ce1c93305d6"},
		{{.Agent, .Git}, "dcb1a5bc02357621a2c5f79e50966166a30e8e199e010bf7ce4da4744846ceb7"},
		{{.Agent} + push, "99b8901bd1f2bc84657b3c118429a63aec1fe070abd855f98bc50150c2fe4fdb"},
		{{.Command}, "e0ae855fd06d0d3786dcb4bb95d91be46e9beb0f175df8656c50708f37b1b659"},
		{{.Command, .Records}, "dc3c8e3e1e53cf2c15d8374efb3167fe037cec8b9e67c44190f654336efed04f"},
		{{.Command, .Plugin}, "59533068db2836dff55a662668e9baebc9f01e8548925a327443609810fd435d"},
		{{.Command, .Container}, "eb28749359cda148460d9d5c8b2806a06e1ae3fdbbfa258a4f6b36f79ab2b012"},
		{{.Command, .Git}, "3983ce101d3847d2bba0b32903d1efa9364b922ab4f22e20543be8f815f22768"},
		{{.Command} + push, "2799cccfa2c7ff696d40693a3bf5534a23a739e055f7cdd3881bc11324ba1c0e"},
		{{.Records}, "0b13e81d47966c4d79b1fc84b4968259cd71423d1ff80dd3d809f3e5d773a4b8"},
		{{.Records, .Plugin}, "99becda215d60d136613f5f156b45f66c363ec43dcff99d255aa71b1712257f5"},
		{{.Records, .Container}, "9532c6a269f3482c15c898f9a994d03cb98cc3d08677d32d24def2de62299049"},
		{{.Records, .Git}, "a89011365ebf8c0c73c6c3bf32890b45f23b08fbcb1bd6207b44d8725581da07"},
		{{.Records} + push, "397e7fde9d84d6d25a30813c5a923946ea3892a60aecba9ec74601d3f019a146"},
		{{.Plugin}, "c413e096dcfef5a78c8a595af03a7c821acf9fc53f6be1777c41f2cecaed4690"},
		{{.Plugin, .Container}, "7d5daff5252d6d176cc00f89715f8c93e8b1b3e472ea4e124939e3228676f542"},
		{{.Plugin, .Git}, "1793e5861e1615f380c6ba93b56637edfe212ba4cade90be6fa9903ecf731eb5"},
		{{.Plugin} + push, "19131ab3c8b9d3304ac0c70a2373af5418e0523dcedf412d8a374eb6b5f93e56"},
		{{.Container}, "3443112927600ce5fb530ba050f9e3897c8b4b75bbd71e02dbe8b84ce8d96212"},
		{{.Container, .Git}, "23df79d54fd219cd2c669fedcb08a51e71fdde3c77e8d2e719669d99b39618cb"},
		{{.Container} + push, "825856dec23c2553f42eabb5d3de0fc77e68a9ba518f564742812765bc37a494"},
		{{.Git}, "80612c73d17f54b0b7ce1b4d27ddc1e7c7e09caf3198a03de8639d4c06a2b8bf"},
		{push, "869343f316b795ed8702b04f55d1e69464045e3e7a8ba6da998b1ab9ada5a9d2"},
		{ALL, "128a8c0c835538ecfcde597382c566000dc01134f33934022483f29aac28f97a"},
	}
	for v in vectors {
		g := sample(v.given, allowances, targets)
		got, ok := seal(&g)
		testing.expectf(t, ok, "not canonical: %v", v.given)
		testing.expectf(t, got == from_hex(v.seal), "wrong seal for %v", v.given)
	}
	testing.expect(t, target_value("acme/demo", ([32]u8)(0x11)) == t1 || target_value("acme/demo", ([32]u8)(0x11)) == t2)
	testing.expect(t, target_value("mail/send", ([32]u8)(0x22)) == t1 || target_value("mail/send", ([32]u8)(0x22)) == t2)
	testing.expect(t, target_value("acme/demo", ([32]u8)(0x11)) == from_hex(ACME_TARGET))
}

@(test)
order_of_lists_does_not_matter_after_sorting :: proc(t: ^testing.T) {
	forward := []([32]u8){([32]u8)(1), ([32]u8)(2), ([32]u8)(3)}
	backward := []([32]u8){([32]u8)(3), ([32]u8)(1), ([32]u8)(2), ([32]u8)(1)}
	testing.expect_value(t, sort_targets(backward), 3)
	testing.expect(t, slice.equal(forward, backward[:3]))
	list := []Allowance{{1, "b"}, {0, "z"}, {0, "a"}}
	sort_allowances(list)
	testing.expect(t, list[0] == Allowance{0, "a"} && list[1] == Allowance{0, "z"} && list[2] == Allowance{1, "b"})
}

@(test)
values_that_are_not_canonical_are_refused :: proc(t: ^testing.T) {
	long := make([]u8, MAX_FIELD + 1)
	defer delete(long)
	bad := []Grant {
		{given = {.Git_Push}},
		{given = {.Agent}, command_dir = "/c"},
		{given = {}, agent = AGENT_VALUE},
		{given = {.Command}, records_dir = "/s"},
		{given = {}, endpoint = "unix:///a"},
		{given = {}, repo = "/r"},
		{given = {}, plugin_dir = "/p"},
		{given = {.Records}, allowances = []Allowance{{1, "b"}, {0, "a"}}},
		{given = {.Records}, allowances = []Allowance{{0, "a"}, {0, "a"}}},
		{given = {.Plugin}, targets = []([32]u8){([32]u8)(2), ([32]u8)(1)}},
		{given = {.Plugin}, targets = []([32]u8){([32]u8)(1), ([32]u8)(1)}},
		{given = {.Command}, command_dir = string(long)},
	}
	for &g, i in bad {
		_, ok := seal(&g)
		testing.expectf(t, !ok, "row %d sealed", i)
	}
}

// Each single change of any field of any section changes the value.
@(test)
every_field_is_sealed :: proc(t: ^testing.T) {
	targets := []([32]u8){([32]u8)(1)}
	other_targets := []([32]u8){([32]u8)(2)}
	allow := []Allowance{{0, "a"}}
	base := sample(ALL, allow, targets)
	reference, ok := seal(&base)
	testing.expect(t, ok)
	changed := make([dynamic]Grant)
	defer delete(changed)
	g := base
	g.agent.executable = "/bin/other"; append(&changed, g); g = base
	g.agent.working_dir = "/x"; append(&changed, g); g = base
	g.agent.home = "/x"; append(&changed, g); g = base
	g.agent.model = "n"; append(&changed, g); g = base
	g.command_dir = "/d"; append(&changed, g); g = base
	g.records_dir = "/t"; append(&changed, g); g = base
	g.allowances = []Allowance{{1, "a"}}; append(&changed, g); g = base
	g.allowances = []Allowance{{0, "c"}}; append(&changed, g); g = base
	g.allowances = []Allowance{}; append(&changed, g); g = base
	g.plugin_dir = "/q"; append(&changed, g); g = base
	g.targets = other_targets; append(&changed, g); g = base
	g.targets = []([32]u8){}; append(&changed, g); g = base
	g.endpoint = "unix:///b.sock"; append(&changed, g); g = base
	g.repo = "/s"; append(&changed, g); g = base
	g.given -= {.Git_Push}; append(&changed, g); g = base
	for &c, i in changed {
		value, sealed := seal(&c)
		testing.expectf(t, sealed, "row %d not canonical", i)
		testing.expectf(t, value != reference, "row %d has the same seal", i)
	}
}

// Every pair of valid need sets against a set-based oracle written with loops.
@(private="file")
all_needs :: proc(out: ^[dynamic]Needs) {
	list := [7]Authority{.Agent, .Command, .Records, .Plugin, .Container, .Git, .Git_Push}
	for mask in 0 ..< 128 {
		set: Needs
		for a, i in list {
			if mask & (1 << uint(i)) != 0 {set += {a}}
		}
		if .Git_Push in set && .Git not_in set {continue}
		append(out, set)
	}
}

@(test)
admission_matches_a_looping_oracle :: proc(t: ^testing.T) {
	sets := make([dynamic]Needs)
	defer delete(sets)
	all_needs(&sets)
	testing.expect_value(t, len(sets), 96)
	for need in sets {
		for given in sets {
			missing, extra, other_missing, given_any, need_any := false, false, false, false, false
			for a in Authority {
				n, g := a in need, a in given
				given_any |= g
				need_any |= n
				missing |= n && !g
				extra |= g && !n
				other_missing |= n && !g && a != .Git_Push
			}
			want := Verdict.Refused
			if !missing && !extra {
				want = .Granted
			} else if missing && !extra && !other_missing {
				want = .Push_Refused
			}
			testing.expect_value(t, admit_run(need, given), want)
			for same in ([2]bool{false, true}) {
				for safety in ([2]bool{false, true}) {
					verdict, live := admit_resume(need, given, same, safety)
					expected, expected_live := Verdict.Refused, Needs{}
					switch {
					case !given_any && !need_any: expected = .Granted
					case !given_any && safety:    expected = .Stop_Only
					case !given_any:              expected = .Refused
					case missing || extra:        expected = want
					case !same:                   expected = .Refused
					case safety:                  expected = .Granted
					case:                         expected, expected_live = .Granted, need
					}
					testing.expect_value(t, verdict, expected)
					testing.expect_value(t, live, expected_live)
				}
			}
		}
	}
}

@(test)
narrow_only_removes :: proc(t: ^testing.T) {
	sets := make([dynamic]Needs)
	defer delete(sets)
	all_needs(&sets)
	for parent in sets {
		for child in sets {
			subset := true
			for a in Authority {
				if a in child && a not_in parent {subset = false}
			}
			got, ok := narrow(parent, child)
			testing.expect_value(t, ok, subset)
			testing.expect_value(t, got, child if subset else Needs{})
		}
	}
}

@(test)
stored_bits_name_the_kind_bytes :: proc(t: ^testing.T) {
	testing.expect_value(t, bits(ALL), u16(0x8B98))
	testing.expect_value(t, bits({.Agent}), u16(1) << 3)
	testing.expect_value(t, bits({.Git, .Git_Push}), u16(1) << 11 | u16(1) << 15)
	back, ok := from_bits(0x8B98)
	testing.expect(t, ok && back == ALL)
	_, unknown := from_bits(1)
	testing.expect(t, !unknown)
}
