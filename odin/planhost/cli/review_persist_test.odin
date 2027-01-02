#+test
#+build darwin
package cli

// Narrow route checks for `review-run --store`. Every case here stops before
// the store, the lease or a child, so none needs a real workspace.

import "core:crypto/sha2"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../../flowrun"
import rp "../../reviewpersist"
import rhost "../../runhost"
import rs "../../runstate"

// Independent expectations written out here, never read from the production
// tables, so an emptied, swapped or misnamed token fails.
@(private = "file")
EXPECT_CAUSES := [rs.Cause]string {
	.None = "none", .Succeeded = "succeeded", .Failed = "failed", .Step_Limit = "step_limit",
	.Timeout = "timeout", .Cancelled = "cancelled", .Stalled = "stalled", .Ambiguous = "ambiguous",
	.Exhausted = "exhausted", .Internal = "internal", .Out_Of_Memory = "out_of_memory",
}

@(private = "file")
EXPECT_STOPS := [rs.Review_Stop]string{.None = "none", .Cap = "cap", .Repeat = "repeat", .Tree_Changed = "tree_changed"}

@(private = "file")
EXPECT_ROLES := [fr.Review_Role]string{.Verify = "verify", .Review = "review", .Repair = "repair", .Accept = "accept"}

@(test)
persist_summary_names_every_enum_variant :: proc(t: ^testing.T) {
	seen: map[string]bool
	defer delete(seen)
	for c in rs.Cause {
		tok := EXPECT_CAUSES[c]
		r: rhost.Review_Result
		r.has_terminal = true
		r.terminal.cause = c
		out := persist_summary(r)
		testing.expect(t, len(tok) > 0, "cause token non-empty")
		testing.expect(t, strings.contains(out, fmt.tprintf("\"cause\":\"%s\"", tok)), "cause token rendered")
		testing.expect_value(t, tok == "none", c == .None)
		testing.expect(t, tok not_in seen, "cause token distinct")
		seen[tok] = true
	}
	clear(&seen)
	for s in rs.Review_Stop {
		tok := EXPECT_STOPS[s]
		r: rhost.Review_Result
		r.has_view = true
		r.view.stop = s
		out := persist_summary(r)
		testing.expect(t, len(tok) > 0, "stop token non-empty")
		testing.expect(t, strings.contains(out, fmt.tprintf("\"stop\":\"%s\"", tok)), "stop token rendered")
		testing.expect_value(t, tok == "none", s == .None)
		testing.expect(t, tok not_in seen, "stop token distinct")
		seen[tok] = true
	}
	clear(&seen)
	for role in fr.Review_Role {
		tok := EXPECT_ROLES[role]
		r: rhost.Review_Result
		r.has_view = true
		r.view.pending = role
		out := persist_summary(r)
		testing.expect(t, len(tok) > 0, "role token non-empty")
		testing.expect(t, strings.contains(out, fmt.tprintf("\"pending\":\"%s\"", tok)), "role token rendered")
		testing.expect(t, tok != "none", "role never none")
		testing.expect(t, tok not_in seen, "role token distinct")
		seen[tok] = true
	}
}

@(private = "file")
PERSIST_SUFFIX :: [?]string{
	"--verify", "v", "--review", "r", "--repair", "p", "--accept", "a", "--authorize-launch",
	"--review-driver", "/bin/claude", "--workdir", "/tmp/w", "--home", "/tmp/h", "plan.json",
}

@(private = "file")
persist_fake :: proc(f: ^Fake, tail: []string) -> int {
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	return review_persist_main(h, tail, review_trusted_hooks())
}

@(private = "file")
persist_tail :: proc(prefix: []string, suffix: []string) -> []string {
	all := make([dynamic]string, 0, len(prefix) + len(suffix), context.temp_allocator)
	append(&all, ..prefix)
	append(&all, ..suffix)
	return all[:]
}

@(test)
review_persist_usage_before_effects :: proc(t: ^testing.T) {
	suffix := PERSIST_SUFFIX
	base := [?]string{"--store", "/tmp/store", "--run-id", "7", "--verifier-contract", "/tmp/contract"}
	cases := [?][]string{
		// A missing, misplaced or malformed prefix.
		persist_tail([]string{"--store", "/tmp/store", "--run-id", "7"}, suffix[:]),
		persist_tail([]string{"--store", "/tmp/store", "--verifier-contract", "/tmp/contract", "--run-id", "7"}, suffix[:]),
		persist_tail([]string{"--verify", "v", "--store", "/tmp/store", "--run-id", "7", "--verifier-contract", "/tmp/contract"}, suffix[2:]),
		persist_tail([]string{"--store", "store", "--run-id", "7", "--verifier-contract", "/tmp/contract"}, suffix[:]),
		persist_tail([]string{"--store", "/tmp/store", "--run-id", "0", "--verifier-contract", "/tmp/contract"}, suffix[:]),
		persist_tail([]string{"--store", "/tmp/store", "--run-id", "07", "--verifier-contract", "/tmp/contract"}, suffix[:]),
		persist_tail([]string{"--store", "/tmp/store", "--run-id", "7", "--verifier-contract", "-x"}, suffix[:]),
		// Duplicate and misplaced resume.
		persist_tail(base[:], persist_tail([]string{"--resume", "--resume"}, suffix[:])),
		persist_tail(base[:], persist_tail(suffix[:len(suffix) - 1], []string{"--resume", "plan.json"})),
		// Limit overrides are forbidden on resume.
		persist_tail(base[:], persist_tail([]string{"--resume", "--max-steps", "3"}, suffix[:])),
		persist_tail(base[:], persist_tail([]string{"--resume", "--deadline-ms", "30"}, suffix[:])),
		// Forbidden shortcuts and repeated flags.
		persist_tail(base[:], persist_tail([]string{"--skip", "v"}, suffix[:])),
		persist_tail(base[:], persist_tail([]string{"--model", "m"}, suffix[:])),
		persist_tail(base[:], persist_tail([]string{"--file", "plan.json"}, suffix[:])),
		persist_tail(base[:], persist_tail([]string{"--store", "/tmp/other"}, suffix[:])),
		persist_tail(base[:], persist_tail([]string{"--verifier-contract", "/tmp/other"}, suffix[:])),
		// Input pins and dependencies have no durable route and are never unchecked.
		persist_tail(base[:], persist_tail([]string{"--param", "k=v"}, suffix[:])),
		persist_tail(base[:], persist_tail([]string{"--allow-dependency", "dep"}, suffix[:])),
		persist_tail(base[:], persist_tail([]string{"--param", "k=v", "--allow-dependency", "dep"}, suffix[:])),
		// An incomplete suffix.
		persist_tail(base[:], []string{"--verify", "v", "--review", "r", "--repair", "p", "--authorize-launch", "plan.json"}),
		persist_tail(base[:], []string{"plan.json"}),
		base[:],
	}
	for tail, i in cases {
		f := Fake{data = transmute([]u8)string(AGENT)}
		testing.expect_value(t, persist_fake(&f, tail), 2)
		testing.expectf(t, f.snaps == 0, "case %d read the plan", i)
		testing.expectf(t, strings.builder_len(f.out) == 0, "case %d wrote output", i)
	}
}

@(private = "file")
persist_scratch :: proc(t: ^testing.T) -> (dir: string, ok: bool) {
	made, err := os.make_directory_temp("", "review-persist-", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	return made, true
}

@(test)
review_persist_contract_rejected_before_plan_and_store :: proc(t: ^testing.T) {
	dir, ok := persist_scratch(t)
	if !ok {return}
	defer os.remove_all(dir)
	oversized, _ := strings.repeat("#", 70000, context.temp_allocator)
	bodies := [?]string{
		"noko-review-contract-1\n",
		"noko-review-contract-2\ncmd 1:61\n",
		"noko-review-contract-1\ncmd 1:61\ncmd 1:61\n",
		"noko-review-contract-1\ncmd 1:6G\n",
		"noko-review-contract-1\nrun 1:61\n",
		"noko-review-contract-1\ncmd 1:61",
		oversized,
	}
	want := [?]string{
		"contract-no-command", "contract-no-version", "contract-duplicate", "contract-bad-hex",
		"contract-unknown-line", "contract-trailing", "contract-unreadable",
	}
	suffix := PERSIST_SUFFIX
	for body, i in bodies {
		path := fmt.tprintf("%s/contract-%d", dir, i)
		if !testing.expect(t, os.write_entire_file_from_string(path, body) == nil) {return}
		tail := persist_tail([]string{"--store", "/tmp/store", "--run-id", "7", "--verifier-contract", path}, suffix[:])
		f := Fake{data = transmute([]u8)string(AGENT)}
		testing.expect_value(t, persist_fake(&f, tail), 1)
		testing.expectf(t, f.snaps == 0, "case %d read the plan", i)
		testing.expectf(t, strings.contains(strings.to_string(f.err), want[i]), "case %d got %s", i, strings.to_string(f.err))
	}
	// A missing file and a final link are unreadable and never followed.
	real := fmt.tprintf("%s/real", dir)
	link := fmt.tprintf("%s/link", dir)
	if !testing.expect(t, os.write_entire_file_from_string(real, "noko-review-contract-1\ncmd 1:61\n") == nil) {return}
	if !testing.expect(t, posix.symlink(strings.clone_to_cstring(real, context.temp_allocator), strings.clone_to_cstring(link, context.temp_allocator)) == .OK) {return}
	for path in ([?]string{link, fmt.tprintf("%s/absent", dir)}) {
		tail := persist_tail([]string{"--store", "/tmp/store", "--run-id", "7", "--verifier-contract", path}, suffix[:])
		f := Fake{data = transmute([]u8)string(AGENT)}
		testing.expect_value(t, persist_fake(&f, tail), 1)
		testing.expect_value(t, f.snaps, 0)
		testing.expect(t, strings.contains(strings.to_string(f.err), "contract-unreadable"))
	}
}

@(test)
review_persist_unknown_role_rejected_before_store :: proc(t: ^testing.T) {
	dir, ok := persist_scratch(t)
	if !ok {return}
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/contract", dir)
	if !testing.expect(t, os.write_entire_file_from_string(path, "noko-review-contract-1\ncmd 1:61\n") == nil) {return}
	suffix := PERSIST_SUFFIX
	// The plan names none of the roles, so admission stops before the store.
	store := fmt.tprintf("%s/store-missing", dir)
	tail := persist_tail([]string{"--store", store, "--run-id", "7", "--verifier-contract", path}, suffix[:])
	f := Fake{data = transmute([]u8)string(AGENT)}
	testing.expect_value(t, persist_fake(&f, tail), 1)
	testing.expect_value(t, f.snaps, 1)
	testing.expect_value(t, f.arms, 0)
	testing.expect(t, strings.contains(strings.to_string(f.err), "invalid_plan"))
	testing.expect(t, !os.exists(store))
}

@(test)
review_persist_production_hooks_fail_closed :: proc(t: ^testing.T) {
	hooks := review_trusted_hooks()
	_, tree_ok := hooks.tree(hooks.ctx)
	_, proof_ok := hooks.proof(hooks.ctx, {0 = 1})
	_, found := hooks.findings(hooks.ctx, nil, nil)
	testing.expect(t, !tree_ok && !proof_ok && !found)
}

// ---- Trusted evidence -------------------------------------------------------

@(private = "file")
Trusted_Case :: struct {
	dir, work, home, store: string,
	contract:               rp.Contract,
	state:                  Trusted_State,
}

@(private = "file")
tt_token :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d:", len(s))
	for c in transmute([]u8)s {fmt.sbprintf(&b, "%02x", c)}
	return strings.to_string(b)
}

@(private = "file")
tt_hex :: proc(data: string) -> string {
	sum: sha2.Context_256
	sha2.init_256(&sum)
	sha2.update(&sum, transmute([]u8)data)
	digest: [32]u8
	sha2.final(&sum, digest[:])
	b := strings.builder_make(context.temp_allocator)
	for c in digest {fmt.sbprintf(&b, "%02x", c)}
	return strings.to_string(b)
}

@(private = "file")
tt_never :: proc(ctx: rawptr) -> bool {return false}

@(private = "file")
tt_always :: proc(ctx: rawptr) -> bool {return true}

// Write one private executable script under the case directory.
@(private = "file")
tt_script :: proc(c: ^Trusted_Case, name, body: string) -> string {
	path := fmt.tprintf("%s/%s", c.dir, name)
	_ = os.write_entire_file_from_string(path, fmt.tprintf("#!/bin/sh\n%s\n", body))
	_ = posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	return path
}

// Open a case with a fresh work tree. The contract body is the command and pin
// lines that follow the version line.
@(private = "file")
tt_open :: proc(t: ^testing.T, c: ^Trusted_Case, lines: string) -> bool {
	made, err := os.make_directory_temp("", "review-trusted-", context.temp_allocator)
	if !testing.expect(t, err == nil) {return false}
	c.dir = made
	c.work = fmt.tprintf("%s/work", made)
	c.home = fmt.tprintf("%s/home", made)
	c.store = fmt.tprintf("%s/store", made)
	for path in ([?]string{c.work, c.home, c.store}) {
		if !testing.expect(t, os.make_directory(path) == nil) {return false}
	}
	if !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/a.txt", c.work), "x") == nil) {return false}
	body := fmt.tprintf("noko-review-contract-1\n%s", lines)
	parsed, perr := rp.parse_contract(transmute([]u8)body, context.allocator)
	if !testing.expect_value(t, perr, rp.Contract_Error.None) {return false}
	c.contract = parsed
	c.state = Trusted_State{
		work = c.work, home = c.home, store = c.store, contract = &c.contract,
		bind = {0 = 7}, cancelled = tt_never, a = context.allocator,
	}
	return true
}

// Replace the case contract and run its proof on one tree digest.
@(private = "file")
tt_prove :: proc(t: ^testing.T, c: ^Trusted_Case, lines: string, tree: [32]u8) -> (digest: [32]u8, ok: bool) {
	rp.contract_destroy(&c.contract)
	body := fmt.tprintf("noko-review-contract-1\n%s", lines)
	parsed, err := rp.parse_contract(transmute([]u8)body, context.allocator)
	if !testing.expect_value(t, err, rp.Contract_Error.None) {return}
	c.contract = parsed
	c.state.contract = &c.contract
	return trusted_proof(&c.state, tree)
}

@(private = "file")
tt_close :: proc(c: ^Trusted_Case) {
	rp.contract_destroy(&c.contract)
	os.remove_all(c.dir)
}

@(test)
review_trusted_findings_canonical_and_strict :: proc(t: ^testing.T) {
	dst: [rp.MAX_FINDINGS]rp.Finding
	first := "prose line\nfinding r1 src/a.txt high first\nnote\nfinding r2 src/b.txt low second\n"
	second := "finding r2 src/b.txt low second\nfinding r1 src/a.txt high first\nfinding r1 src/a.txt high first\n"
	n1, ok1 := trusted_findings(transmute([]u8)first, dst[:])
	set1, digest1, err1 := rp.canonical_set(dst[:n1])
	defer delete(set1)
	n2, ok2 := trusted_findings(transmute([]u8)second, dst[:])
	set2, digest2, err2 := rp.canonical_set(dst[:n2])
	defer delete(set2)
	testing.expect(t, ok1 && ok2 && err1 == .None && err2 == .None && n1 == 2 && n2 == 3)
	// Display order, duplicates and prose never reach the canonical bytes.
	testing.expect(t, digest1 == digest2 && string(set1) == string(set2))
	bad := [?]string{
		"", "only prose\n", "finding r1 src/a.txt high\n", "finding r1 src/a.txt severe d\n",
		"finding r1 src/a.txt high two words\n", "finding r1 /abs high d\n", "finding r1 ../a high d\n",
		"finding  r1 src/a.txt high d\n", "finding r1 src/a.txt high d\r\n",
	}
	for body, i in bad {
		got, ok := trusted_findings(transmute([]u8)body, dst[:])
		if ok {
			// Shape errors that the parser admits must fail canonical validation.
			_, _, err := rp.canonical_set(dst[:got])
			testing.expectf(t, err != .None, "case %d accepted", i)
		}
	}
	// One more finding than the destination holds is refused.
	_, over := trusted_findings(transmute([]u8)first, dst[:1])
	testing.expect(t, !over)
}

@(test)
review_trusted_tree_scope_pins_and_links :: proc(t: ^testing.T) {
	c: Trusted_Case
	if !tt_open(t, &c, fmt.tprintf("cmd %s\npin a.txt %s\n", tt_token("/bin/echo"), tt_hex("x"))) {return}
	defer tt_close(&c)
	base, ok := trusted_tree(&c.state)
	testing.expect(t, ok && base != [32]u8{})
	again, ok2 := trusted_tree(&c.state)
	testing.expect(t, ok2 && again == base)
	testing.expect_value(t, trusted_admit(&c.state), "")
	// Git metadata at the root is outside the scope. Other files are inside it.
	_ = os.make_directory(fmt.tprintf("%s/.git", c.work))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.git/HEAD", c.work), "ref")
	same, ok3 := trusted_tree(&c.state)
	testing.expect(t, ok3 && same == base)
	_ = os.make_directory(fmt.tprintf("%s/sub", c.work))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/sub/b.txt", c.work), "b")
	grown, ok4 := trusted_tree(&c.state)
	testing.expect(t, ok4 && grown != base)
	// The plan and contract binding is part of the digest.
	c.state.bind = {0 = 8}
	other, ok5 := trusted_tree(&c.state)
	testing.expect(t, ok5 && other != grown)
	c.state.bind = {0 = 7}
	// A mode change is a change.
	b := strings.clone_to_cstring(fmt.tprintf("%s/sub/b.txt", c.work), context.temp_allocator)
	_ = posix.chmod(b, {.IRUSR, .IWUSR, .IXUSR})
	moded, ok6 := trusted_tree(&c.state)
	testing.expect(t, ok6 && moded != grown)
	// A link anywhere in the scope fails closed.
	link := strings.clone_to_cstring(fmt.tprintf("%s/sub/l", c.work), context.temp_allocator)
	testing.expect(t, posix.symlink("b.txt", link) == .OK)
	_, linked := trusted_tree(&c.state)
	testing.expect(t, !linked)
	testing.expect_value(t, trusted_admit(&c.state), "tree-unreadable")
	_ = posix.unlink(link)
	// An edit of the pinned file is refused before launch and by the hook.
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/a.txt", c.work), "z")
	_, pinned := trusted_tree(&c.state)
	testing.expect(t, !pinned)
	testing.expect_value(t, trusted_admit(&c.state), "pin-mismatch")
}

@(test)
review_trusted_scope_excludes_store_and_home :: proc(t: ^testing.T) {
	c: Trusted_Case
	if !tt_open(t, &c, fmt.tprintf("cmd %s\n", tt_token("/bin/echo"))) {return}
	defer tt_close(&c)
	testing.expect_value(t, trusted_admit(&c.state), "")
	// A sibling that only shares a name prefix is outside.
	c.state.store = fmt.tprintf("%s2", c.work)
	testing.expect_value(t, trusted_admit(&c.state), "")
	c.state.store = fmt.tprintf("%s/store", c.work)
	testing.expect_value(t, trusted_admit(&c.state), "scope-overlap")
	c.state.store = c.store
	c.state.home = c.work
	testing.expect_value(t, trusted_admit(&c.state), "scope-overlap")
}

@(test)
review_trusted_proof_runs_the_contract_in_order :: proc(t: ^testing.T) {
	c: Trusted_Case
	if !tt_open(t, &c, "cmd 1:61\n") {return}
	rp.contract_destroy(&c.contract)
	defer tt_close(&c)
	// Scripts live beside the tree. One reads the tree through its current directory.
	show := tt_script(&c, "show.sh", "cat a.txt")
	quiet := tt_script(&c, "quiet.sh", "exit 0")
	fail := tt_script(&c, "fail.sh", "exit 3")
	mark := tt_script(&c, "mark.sh", fmt.tprintf("touch \"%s/ran\"", c.dir))
	prove :: tt_prove
	tree := [32]u8{0 = 1}
	both := fmt.tprintf("cmd %s\ncmd %s\n", tt_token(show), tt_token(quiet))
	swapped := fmt.tprintf("cmd %s\ncmd %s\n", tt_token(quiet), tt_token(show))
	p1, ok1 := prove(t, &c, both, tree)
	p2, ok2 := prove(t, &c, both, tree)
	testing.expect(t, ok1 && ok2 && p1 == p2 && p1 != [32]u8{})
	// The tree, the command order and the output all change the proof.
	p3, ok3 := prove(t, &c, both, [32]u8{0 = 2})
	p4, ok4 := prove(t, &c, swapped, tree)
	testing.expect(t, ok3 && ok4 && p3 != p1 && p4 != p1)
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/a.txt", c.work), "y")
	p5, ok5 := prove(t, &c, both, tree)
	testing.expect(t, ok5 && p5 != p1)
	// A nonzero exit, a missing or relative executable and an argv with a NUL leave no proof.
	failing := fmt.tprintf("cmd %s\ncmd %s\n", tt_token(quiet), tt_token(fail))
	_, f1 := prove(t, &c, failing, tree)
	_, f2 := prove(t, &c, fmt.tprintf("cmd %s\n", tt_token(fmt.tprintf("%s/absent", c.dir))), tree)
	_, f3 := prove(t, &c, "cmd 1:61\n", tree)
	_, f4 := prove(t, &c, fmt.tprintf("cmd %s 1:00\n", tt_token(quiet)), tree)
	testing.expect(t, !f1 && !f2 && !f3 && !f4)
	// A cancelled run launches nothing.
	c.state.cancelled = tt_always
	_, cancelled := prove(t, &c, fmt.tprintf("cmd %s\n", tt_token(mark)), tree)
	testing.expect(t, !cancelled && !os.exists(fmt.tprintf("%s/ran", c.dir)))
	c.state.cancelled = tt_never
	_, ran := prove(t, &c, fmt.tprintf("cmd %s\n", tt_token(mark)), tree)
	testing.expect(t, ran && os.exists(fmt.tprintf("%s/ran", c.dir)))
}
