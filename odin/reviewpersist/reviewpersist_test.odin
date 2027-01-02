#+test
package reviewpersist

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
ZERO_HASH :: "0000000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
valid_contract :: proc() -> string {
	return "noko-review-contract-1\n# comment\ncmd 4:74657374 2:2d76\ncmd 4:6c696e74\npin b/two.txt " + ZERO_HASH + "\npin a/one.txt " + ZERO_HASH + "\n"
}

@(private = "file")
parse :: proc(s: string) -> (Contract, Contract_Error) {
	return parse_contract(transmute([]u8)s)
}

@(private = "file")
expect_err :: proc(t: ^testing.T, s: string, want: Contract_Error, loc := #caller_location) {
	c, err := parse(s)
	if err == .None {contract_destroy(&c)}
	testing.expect_value(t, err, want, loc)
}

@(test)
contract_valid_parses_and_sorts_pins :: proc(t: ^testing.T) {
	c, err := parse(valid_contract())
	defer contract_destroy(&c)
	testing.expect_value(t, err, Contract_Error.None)
	testing.expect_value(t, len(c.commands), 2)
	testing.expect_value(t, len(c.commands[0]), 2)
	testing.expect_value(t, string(c.commands[0][0]), "test")
	testing.expect_value(t, c.pins[0].path, "a/one.txt")
}

@(test)
contract_rejections :: proc(t: ^testing.T) {
	expect_err(t, "", .No_Version)
	expect_err(t, "noko-review-contract-2\ncmd 1:61\n", .No_Version)
	expect_err(t, "noko-review-contract-1\n", .No_Command)
	expect_err(t, "noko-review-contract-1\npin a " + ZERO_HASH + "\n", .No_Command)
	expect_err(t, "noko-review-contract-1\ncmd 1:61", .Trailing)
	expect_err(t, "noko-review-contract-1\nrun 1:61\n", .Unknown_Line)
	expect_err(t, "noko-review-contract-1\n\n", .Unknown_Line)
	expect_err(t, "noko-review-contract-1\ncmd\n", .Bad_Token)
	expect_err(t, "noko-review-contract-1\ncmd 1:61 1:61  1:62\n", .Bad_Token)
	expect_err(t, "noko-review-contract-1\ncmd 1:6G\n", .Bad_Hex)
	expect_err(t, "noko-review-contract-1\ncmd 1:6A\n", .Bad_Hex)
	expect_err(t, "noko-review-contract-1\ncmd 2:61\n", .Bad_Hex)
	expect_err(t, "noko-review-contract-1\ncmd 61\n", .Bad_Token)
	expect_err(t, "noko-review-contract-1\ncmd 01:61\n", .Bad_Token)
	expect_err(t, "noko-review-contract-1\ncmd 0:\n", .Bad_Token)
	expect_err(t, "noko-review-contract-1\ncmd 1:61\ncmd 1:61\n", .Duplicate)
	expect_err(t, "noko-review-contract-1\ncmd 1:61\npin a " + ZERO_HASH + "\npin a " + ZERO_HASH + "\n", .Duplicate)
	expect_err(t, "noko-review-contract-1\ncmd 1:61\npin /abs " + ZERO_HASH + "\n", .Bad_Path)
	expect_err(t, "noko-review-contract-1\ncmd 1:61\npin ../up " + ZERO_HASH + "\n", .Bad_Path)
	expect_err(t, "noko-review-contract-1\ncmd 1:61\npin a/./b " + ZERO_HASH + "\n", .Bad_Path)
	expect_err(t, "noko-review-contract-1\ncmd 1:61\npin a abc\n", .Bad_Hex)
	expect_err(t, "noko-review-contract-1\ncmd 1:61\npin a\n", .Unknown_Line)
	expect_err(t, "noko-review-contract-1\ncmd 1:61\npin a " + ZERO_HASH + " extra\n", .Unknown_Line)
}

@(test)
contract_pin_path_ceiling_matches_exported_constant :: proc(t: ^testing.T) {
	seg := strings.repeat("a/", (MAX_PIN_PATH - 1) / 2, context.temp_allocator)
	exact := strings.concatenate({seg, strings.repeat("b", MAX_PIN_PATH - len(seg), context.temp_allocator)}, context.temp_allocator)
	testing.expect_value(t, len(exact), MAX_PIN_PATH)
	over := strings.concatenate({exact, "b"}, context.temp_allocator)
	c, err := parse(fmt.tprintf("noko-review-contract-1\ncmd 1:61\npin %s %s\n", exact, ZERO_HASH))
	testing.expect_value(t, err, Contract_Error.None)
	if err == .None {contract_destroy(&c)}
	expect_err(t, fmt.tprintf("noko-review-contract-1\ncmd 1:61\npin %s %s\n", over, ZERO_HASH), .Bad_Path)
	// Traversal is still refused at the larger ceiling.
	bad := strings.concatenate({exact[:MAX_PIN_PATH - 3], "/.."}, context.temp_allocator)
	expect_err(t, fmt.tprintf("noko-review-contract-1\ncmd 1:61\npin %s %s\n", bad, ZERO_HASH), .Bad_Path)
	// Finding locations keep their own ceiling.
	testing.expect(t, !location_ok(strings.repeat("x", MAX_LOCATION_BYTES + 1, context.temp_allocator)))
	testing.expect(t, location_ok(strings.repeat("x", MAX_LOCATION_BYTES, context.temp_allocator)))
}

@(test)
contract_bounds ::proc(t: ^testing.T) {
	var := strings.builder_make()
	defer strings.builder_destroy(&var)
	strings.write_string(&var, CONTRACT_VERSION)
	strings.write_string(&var, "\n")
	for i in 0 ..< MAX_COMMANDS + 1 {
		fmt.sbprintf(&var, "cmd 1:%02x\n", i + 1)
	}
	expect_err(t, strings.to_string(var), .Too_Many)

	strings.builder_reset(&var)
	strings.write_string(&var, "noko-review-contract-1\ncmd")
	for _ in 0 ..< MAX_ARGV + 1 {strings.write_string(&var, " 1:61")}
	strings.write_string(&var, "\n")
	expect_err(t, strings.to_string(var), .Too_Many)

	// The longest legal vector passes and one byte more is too long.
	strings.builder_reset(&var)
	strings.write_string(&var, "noko-review-contract-1\ncmd 4096:")
	for _ in 0 ..< MAX_TOKEN_BYTES {strings.write_string(&var, "61")}
	strings.write_string(&var, "\n")
	c, err := parse(strings.to_string(var))
	testing.expect_value(t, err, Contract_Error.None)
	if err == .None {contract_destroy(&c)}
	strings.builder_reset(&var)
	strings.write_string(&var, "noko-review-contract-1\ncmd 4097:")
	for _ in 0 ..< MAX_TOKEN_BYTES + 1 {strings.write_string(&var, "61")}
	strings.write_string(&var, "\n")
	expect_err(t, strings.to_string(var), .Too_Long)

	strings.builder_reset(&var)
	strings.write_string(&var, "noko-review-contract-1\ncmd 1:61\n")
	for i in 0 ..< MAX_PINS + 1 {
		fmt.sbprintf(&var, "pin f%d %s\n", i, ZERO_HASH)
	}
	expect_err(t, strings.to_string(var), .Too_Many)

	big := make([]u8, MAX_CONTRACT_BYTES + 1)
	defer delete(big)
	_, berr := parse_contract(big)
	testing.expect_value(t, berr, Contract_Error.Too_Large)
}

@(test)
contract_digest_binds_order_pins_and_ignores_comments :: proc(t: ^testing.T) {
	a, ea := parse("noko-review-contract-1\ncmd 1:61\ncmd 1:62\n")
	defer contract_destroy(&a)
	b, eb := parse("noko-review-contract-1\n# other note\ncmd 1:61\ncmd 1:62\n")
	defer contract_destroy(&b)
	r, er := parse("noko-review-contract-1\ncmd 1:62\ncmd 1:61\n")
	defer contract_destroy(&r)
	p, ep := parse("noko-review-contract-1\ncmd 1:61\ncmd 1:62\npin a " + ZERO_HASH + "\n")
	defer contract_destroy(&p)
	testing.expect(t, ea == .None && eb == .None && er == .None && ep == .None)
	testing.expect(t, a.digest == b.digest)
	testing.expect(t, a.digest != r.digest)
	testing.expect(t, a.digest != p.digest)
	testing.expect(t, resume_matches(a.digest, b))
	testing.expect(t, !resume_matches(a.digest, r))
	// Pins sorted by path give one digest for either file order.
	x, _ := parse("noko-review-contract-1\ncmd 1:61\npin a " + ZERO_HASH + "\npin b " + ZERO_HASH + "\n")
	defer contract_destroy(&x)
	y, _ := parse("noko-review-contract-1\ncmd 1:61\npin b " + ZERO_HASH + "\npin a " + ZERO_HASH + "\n")
	defer contract_destroy(&y)
	testing.expect(t, x.digest == y.digest)
	changed := p.pins[0]
	changed.hash[0] ~= 1
	testing.expect(t, pin_matches(p.pins[0], p.pins[0].hash))
	testing.expect(t, !pin_matches(p.pins[0], changed.hash))
}

@(private = "file")
finding :: proc(rule, loc: string, sev: Severity, defect: string) -> Finding {
	return {rule = rule, location = loc, severity = sev, defect = defect}
}

@(test)
findings_canonical_order_and_duplicates :: proc(t: ^testing.T) {
	one := finding("R1", "src/a.odin", .High, "D1")
	two := finding("R2", "src/b.odin", .Low, "D2")
	s1, d1, e1 := canonical_set([]Finding{one, two})
	defer delete(s1)
	s2, d2, e2 := canonical_set([]Finding{two, one, two, one})
	defer delete(s2)
	testing.expect_value(t, e1, Finding_Error.None)
	testing.expect_value(t, e2, Finding_Error.None)
	testing.expect(t, d1 == d2)
	testing.expect_value(t, string(s1), string(s2))
	three := finding("R3", "src/c.odin", .High, "D3")
	s3, d3, _ := canonical_set([]Finding{one, three})
	defer delete(s3)
	testing.expect(t, d1 != d3)
	// Severity is part of the identity.
	sev := finding("R1", "src/a.odin", .Critical, "D1")
	s4, d4, _ := canonical_set([]Finding{sev, two})
	defer delete(s4)
	testing.expect(t, d1 != d4)
}

@(test)
findings_validation :: proc(t: ^testing.T) {
	ok := finding("R1", "src/a.odin", .High, "D1")
	cases := [?]struct {f: Finding, want: Finding_Error}{
		{finding("", "src/a.odin", .High, "D1"), .Bad_Rule},
		{finding("R 1", "src/a.odin", .High, "D1"), .Bad_Rule},
		{finding("R1", "/etc/passwd", .High, "D1"), .Bad_Location},
		{finding("R1", "a/../b", .High, "D1"), .Bad_Location},
		{finding("R1", "a//b", .High, "D1"), .Bad_Location},
		{finding("R1", "a\\b", .High, "D1"), .Bad_Location},
		{finding("R1", "src/a.odin", .Invalid, "D1"), .Bad_Severity},
		{finding("R1", "src/a.odin", Severity(9), "D1"), .Bad_Severity},
		{finding("R1", "src/a.odin", .High, ""), .Bad_Defect},
	}
	for c in cases {
		s, _, e := canonical_set([]Finding{ok, c.f})
		delete(s)
		testing.expect_value(t, e, c.want)
	}
	_, _, empty := canonical_set(nil)
	testing.expect_value(t, empty, Finding_Error.Empty)
	many := make([]Finding, MAX_FINDINGS + 1)
	defer delete(many)
	for i in 0 ..< len(many) {many[i] = ok}
	_, _, over := canonical_set(many)
	testing.expect_value(t, over, Finding_Error.Too_Many)
	s, _, full := canonical_set(many[:MAX_FINDINGS])
	delete(s)
	testing.expect_value(t, full, Finding_Error.None)
}

@(private = "file")
set_digest :: proc(rule: string) -> Digest {
	s, d, _ := canonical_set([]Finding{finding(rule, "src/x.odin", .High, "D")})
	delete(s)
	return d
}

@(test)
convergence_repeat_stops_at_second_equal_rejection :: proc(t: ^testing.T) {
	c := conv_create()
	a := set_digest("A")
	testing.expect_value(t, conv_reject(&c, a), Next.Repair)
	testing.expect_value(t, c.streak, u32(1))
	// Repair and fresh verification call nothing here, so the streak holds.
	testing.expect_value(t, conv_reject(&c, a), Next.Stop_Repeat)
	testing.expect_value(t, c.visits, u32(2))
	testing.expect(t, c.stopped)
	testing.expect_value(t, conv_reject(&c, a), Next.Rejected_State)
	testing.expect_value(t, c.visits, u32(2))
}

@(test)
convergence_changed_set_restarts_streak_and_cap_stops :: proc(t: ^testing.T) {
	c := conv_create()
	testing.expect_value(t, conv_reject(&c, set_digest("A")), Next.Repair)
	testing.expect_value(t, conv_reject(&c, set_digest("B")), Next.Repair)
	testing.expect_value(t, c.streak, u32(1))
	testing.expect_value(t, conv_reject(&c, set_digest("C")), Next.Repair)
	// Fourth visit is both the cap and a repeat. Cap has priority.
	testing.expect_value(t, conv_reject(&c, set_digest("C")), Next.Stop_Cap)
	testing.expect_value(t, c.visits, u32(MAX_VISITS))
	testing.expect_value(t, c.streak, u32(2))
}

@(test)
convergence_skip_pass_and_validity :: proc(t: ^testing.T) {
	c := conv_create()
	a := set_digest("A")
	testing.expect_value(t, conv_reject(&c, a), Next.Repair)
	testing.expect_value(t, conv_skip(&c), Next.Repair)
	testing.expect_value(t, c.streak, u32(1))
	testing.expect_value(t, c.visits, u32(2))
	testing.expect_value(t, conv_reject(&c, a), Next.Stop_Repeat)

	p := conv_create()
	testing.expect_value(t, conv_reject(&p, a), Next.Repair)
	testing.expect(t, conv_pass(&p))
	testing.expect_value(t, p.streak, u32(0))
	testing.expect_value(t, p.visits, u32(1))
	testing.expect_value(t, conv_reject(&p, a), Next.Repair)
	testing.expect_value(t, p.streak, u32(1))

	// Stored limits other than the constants and impossible counters fail.
	bad := conv_create()
	bad.max_visits = 9
	testing.expect(t, !conv_valid(bad))
	testing.expect_value(t, conv_reject(&bad, a), Next.Rejected_State)
	bad = conv_create()
	bad.streak = 1
	testing.expect(t, !conv_valid(bad))
	bad = conv_create()
	bad.claim = 0
	testing.expect(t, !conv_valid(bad))
	testing.expect(t, !conv_pass(nil))
}

@(test)
claim_generation_is_durable_fencing :: proc(t: ^testing.T) {
	c := conv_create()
	testing.expect_value(t, c.claim, u64(1))
	g2, ok2 := claim_reopen(&c, false)
	testing.expect(t, ok2)
	testing.expect_value(t, g2, u64(2))
	g3, ok3 := claim_reopen(&c, false)
	testing.expect(t, ok3)
	testing.expect_value(t, g3, u64(3))
	// A late reply from generation one changes nothing.
	testing.expect(t, !claim_current(c, 1))
	testing.expect(t, claim_current(c, 3))
	// A terminal reopen commits no claim.
	g, ok := claim_reopen(&c, true)
	testing.expect(t, ok)
	testing.expect_value(t, g, u64(3))
	testing.expect_value(t, c.claim, u64(3))
	// Overflow is checked before the write.
	c.claim = max(u64)
	_, over := claim_reopen(&c, false)
	testing.expect(t, !over)
	testing.expect_value(t, c.claim, max(u64))
}

@(test)
claim_replay_rejects_gaps_repeats_and_decrements :: proc(t: ^testing.T) {
	testing.expect(t, claim_replay([]u64{1}))
	testing.expect(t, claim_replay([]u64{1, 2, 3}))
	testing.expect(t, !claim_replay(nil))
	testing.expect(t, !claim_replay([]u64{2}))
	testing.expect(t, !claim_replay([]u64{1, 3}))
	testing.expect(t, !claim_replay([]u64{1, 1}))
	testing.expect(t, !claim_replay([]u64{1, 2, 1}))
}

@(test)
cause_codes_are_bounded_and_distinct :: proc(t: ^testing.T) {
	seen: [len(Contract_Error)]string
	for e in Contract_Error {
		code := contract_cause(e)
		testing.expect(t, len(code) > 0 && len(code) <= 32)
		for prior in seen[:int(e)] {
			testing.expect(t, prior != code)
		}
		seen[int(e)] = code
	}
	testing.expect_value(t, contract_cause(.None), "none")
}

@(test)
findings_field_bounds_and_trailing_slash :: proc(t: ^testing.T) {
	rule, _ := strings.repeat("r", MAX_RULE_BYTES)
	defer delete(rule)
	long_rule, _ := strings.repeat("r", MAX_RULE_BYTES + 1)
	defer delete(long_rule)
	defect, _ := strings.repeat("d", MAX_DEFECT_BYTES)
	defer delete(defect)
	long_defect, _ := strings.repeat("d", MAX_DEFECT_BYTES + 1)
	defer delete(long_defect)

	s, _, e := canonical_set([]Finding{finding(rule, "a/b", .Low, defect)})
	delete(s)
	testing.expect_value(t, e, Finding_Error.None)
	_, _, e = canonical_set([]Finding{finding(long_rule, "a/b", .Low, "D")})
	testing.expect_value(t, e, Finding_Error.Bad_Rule)
	_, _, e = canonical_set([]Finding{finding("R", "a/b", .Low, long_defect)})
	testing.expect_value(t, e, Finding_Error.Bad_Defect)
	_, _, e = canonical_set([]Finding{finding("R", "a/b/", .Low, "D")})
	testing.expect_value(t, e, Finding_Error.Bad_Location)
}

@(test)
convergence_cap_stops_after_skips_and_never_refunds :: proc(t: ^testing.T) {
	c := conv_create()
	for _ in 0 ..< MAX_VISITS - 1 {
		testing.expect_value(t, conv_skip(&c), Next.Repair)
	}
	testing.expect_value(t, conv_skip(&c), Next.Stop_Cap)
	testing.expect(t, c.stopped)
	testing.expect(t, !conv_pass(&c))
	testing.expect_value(t, c.visits, u32(MAX_VISITS))
	// A pass after an earlier rejection keeps the consumed visit.
	p := conv_create()
	testing.expect_value(t, conv_reject(&p, set_digest("A")), Next.Repair)
	testing.expect(t, conv_pass(&p))
	testing.expect_value(t, p.visits, u32(1))
}
