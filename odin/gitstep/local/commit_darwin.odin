#+build darwin
package gitstep_local

// The commit effect (section 6.3). The worktree is never written. An attempt
// that repeats a ticket finds the ticket's own commit in the reflog first.

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import gs ".."

// Paths in one git call; commandrun takes 64 arguments.
@(private)
BATCH :: 24

@(private)
Commit_Run :: struct {
	r:       ^Run, // lifetime: the Run of the enclosing call
	at:      Attempt,
	in_:     gs.Commit_Input, // lifetime: borrowed for the call
	out:     []u8, // lifetime: borrowed for the call
	repo:    ^Repo, // arena
	branch:  string, // arena
	parent:  gs.Oid, // the tip the commit is made on
	known:   bool, // reconciliation settled what earlier attempts did
	updating: bool,
	made:    gs.Oid, // the commit that exists, for index_not_updated; empty for none
}

// What the reflogs of all branches say about this ticket.
@(private)
Scan :: struct {
	ok, elsewhere:   bool,
	entry:           bool, // an entry of the token on this branch
	contained:       bool, // the chosen one is in the branch
	at_tip:          bool,
	tip_is_parent:   bool,
	chosen:          gs.Oid,
}

@(private)
concat :: proc(c: ^Commit_Run, parts: ..string) -> (string, bool) {
	return join(c.r.a, ..parts)
}

// Is the revision contained in the branch. p is set only when it cannot be told.
@(private)
is_ancestor :: proc(r: ^Run, commit, of: string, mode: Mode) -> (yes: bool, p: Problem) {
	end := git_run(r, {"merge-base", "--is-ancestor", commit, of}, nil, nil, mode)
	if end.status == .Ok {return true, {}}
	if end.status == .Exit && end.code == 1 {return false, {}}
	return false, check(end)
}

// Reads the reflogs. A scan that cannot be read is ok = false, not a problem;
// cancel, a lost guard and a git that never ran are problems.
@(private)
scan :: proc(c: ^Commit_Run, mode: Mode) -> (found: Scan, p: Problem) {
	r := c.r
	message, ok := concat(c, "noko-git-step:", c.at.token)
	grep, ok2 := concat(c, "--grep-reflog=", message)
	if !ok || !ok2 {return {}, refuse(.Memory)}
	// Use fully qualified ref selection so %gD can be compared with symbolic-ref.
	end := git_run(r, {"log", "--walk-reflogs", "--fixed-strings", grep, "--format=%H%x00%gD%x00%gs", "--glob=refs/heads/*"},
		nil, nil, mode)
	#partial switch end.status {
	case .Ok:
	case .Cancelled, .Lost, .Not_Launched: return {}, check(end)
	case: return {}, {}
	}
	entries := make([dynamic]gs.Oid, r.a)
	rest := string(end.out)
	for len(rest) > 0 {
		newline := strings.index_byte(rest, '\n')
		if newline < 0 {return {}, {}}
		line := rest[:newline]
		rest = rest[newline + 1:]
		first := strings.index_byte(line, 0)
		if first < 0 {return {}, {}}
		tail := line[first + 1:]
		second := strings.index_byte(tail, 0)
		if second < 0 {return {}, {}}
		selector, subject := tail[:second], tail[second + 1:]
		if subject != message {continue}
		oid, good := gs.oid_parse(line[:first])
		brace := strings.index(selector, "@{")
		if !good || brace < 0 {return {}, {}}
		if selector[:brace] != c.branch {
			found.elsewhere = true
			continue
		}
		if _, err := append(&entries, oid); err != nil {return {}, refuse(.Memory)}
	}
	found.ok = true
	if len(entries) == 0 {return found, {}}
	found.entry, found.chosen = true, entries[0]
	for &entry in entries {
		yes, q := is_ancestor(r, gs.oid_text(&entry), c.branch, mode)
		if q.kind == .Refuse {return {}, {}}
		if q.kind != .Go {return {}, q}
		if yes {
			found.contained, found.chosen = true, entry
			break
		}
	}
	return found, {}
}

// Whether the branch's tip is the chosen entry or its parent.
@(private)
relate :: proc(c: ^Commit_Run, found: ^Scan, tip: gs.Oid, mode: Mode) -> Problem {
	if !found.entry {return {}}
	found.at_tip = found.chosen == tip
	if found.contained {return {}}
	parent_rev, ok := concat(c, gs.oid_text(&found.chosen), "^")
	if !ok {return refuse(.Memory)}
	parent, p := rev_of(c.r, c.repo, parent_rev, mode, .Git)
	if p.kind == .Refuse {
		found.ok = false
		return {}
	}
	if p.kind != .Go {return p}
	found.tip_is_parent = parent == tip
	return {}
}

// The `ls-files -s -v -z` records of the listed paths, all batches together.
@(private)
listed_entries :: proc(c: ^Commit_Run, env: []Env_Pair, mode: Mode) -> (out: []u8, p: Problem) {
	all := make([dynamic]u8, c.r.a)
	files := c.in_.files
	for start := 0; start < len(files); start += BATCH {
		batch := files[start:min(start + BATCH, len(files))]
		args: [5 + BATCH]string
		args[0], args[1], args[2], args[3], args[4] = "ls-files", "-s", "-v", "-z", "--"
		n := 5 + copy(args[5:], batch)
		end := git_run(c.r, args[:n], nil, env, mode)
		if q := check(end); q.kind != .Go {return nil, q}
		if len(all) + len(end.out) > gs.MAX_OUTPUT {return nil, refuse(.Git)}
		if _, err := append(&all, ..end.out); err != nil {return nil, refuse(.Memory)}
	}
	return all[:], {} // safety: the array belongs to the call arena, which releases it whole
}

@(private)
index_of :: proc(files: []string, name: string) -> (int, bool) {
	return slice.binary_search(files, name)
}

// The paths of the index that differ from the tree of base.
@(private)
index_names :: proc(c: ^Commit_Run, base: string, env: []Env_Pair) -> (names: [dynamic]string, p: Problem) {
	names.allocator = c.r.a
	end := git_run(c.r, {"diff-index", "--cached", "--name-only", "--no-renames", "-z", base}, nil, env, .Normal)
	if q := check(end); q.kind != .Go {return names, q}
	rest := string(end.out)
	for len(rest) > 0 {
		at := strings.index_byte(rest, 0)
		if at < 0 {return names, refuse(.Git)}
		if _, err := append(&names, rest[:at]); err != nil {return names, refuse(.Memory)}
		rest = rest[at + 1:]
	}
	return names, {}
}

@(private)
File_State :: struct {
	tracked: bool,
	mode:    string, // the index mode of a tracked file; borrows the listing
	present: bool, // in the worktree
	seen:    Seen_File,
}

// Tags and modes of the listed paths from the listing of step 6.
@(private)
read_listing :: proc(c: ^Commit_Run, listing: []u8, states: []File_State) -> Problem {
	rest := string(listing)
	for len(rest) > 0 {
		at := strings.index_byte(rest, 0)
		if at < 0 {return refuse(.Git)}
		record := rest[:at]
		rest = rest[at + 1:]
		tab := strings.index_byte(record, '\t')
		if tab < 0 || len(record) < 10 || record[1] != ' ' {return refuse(.Git)}
		i, listed := index_of(c.in_.files, record[tab + 1:])
		if !listed {continue}
		tag := record[0]
		if tag == 'S' || tag >= 'a' && tag <= 'z' {return refuse(.Index)}
		states[i].tracked, states[i].mode = true, record[2:8]
	}
	return {}
}

// Step 5 to 7: nothing foreign is staged, every file is acceptable and no
// filter applies.
@(private)
examine :: proc(c: ^Commit_Run, env: []Env_Pair, parent: string) -> (states: []File_State, listing: []u8, p: Problem) {
	r := c.r
	files := c.in_.files
	unmerged := git_run(r, {"ls-files", "--unmerged", "-z"}, nil, env, .Normal)
	if q := check(unmerged); q.kind != .Go {return nil, nil, q}
	if len(unmerged.out) != 0 {return nil, nil, refuse(.Index)}
	staged, q := index_names(c, parent, env)
	if q.kind != .Go {return nil, nil, q}
	err: mem.Allocator_Error
	states, err = make([]File_State, len(files), r.a)
	if err != nil {return nil, nil, refuse(.Memory)}
	for name in staged {
		i, listed := index_of(files, name)
		if !listed {return nil, nil, refuse(.Staged)}
		states[i].tracked = true // a staged removal is still a tracked file
	}
	entries, unread := listed_entries(c, env, .Normal)
	if unread.kind != .Go {return nil, nil, unread}
	listing = entries
	if s := read_listing(c, listing, states); s.kind != .Go {return nil, nil, s}
	for path, i in files {
		seen, found := look(r.h.repo, path)
		switch found {
		case .Refused: return nil, nil, refuse(.File)
		case .Missing:
			if !states[i].tracked {return nil, nil, refuse(.File)}
		case .Found:
			states[i].present, states[i].seen = true, seen
		}
	}
	paths := make([dynamic]u8, r.a)
	for path in files {
		if !add(&paths, path, "\x00") {return nil, nil, refuse(.Memory)}
	}
	attrs := git_run(r, {"check-attr", "--stdin", "-z", "filter"}, paths[:], env, .Normal)
	if s := check(attrs); s.kind != .Go {return nil, nil, s}
	rest := string(attrs.out)
	count := 0
	for len(rest) > 0 {
		fields: [3]string
		for k in 0 ..< 3 {
			at := strings.index_byte(rest, 0)
			if at < 0 {return nil, nil, refuse(.Git)}
			fields[k], rest = rest[:at], rest[at + 1:]
		}
		if fields[1] != "filter" || fields[2] != "unspecified" && fields[2] != "unset" {
			return nil, nil, refuse(.Filter)
		}
		count += 1
	}
	if count != len(files) {return nil, nil, refuse(.Git)}
	return states, listing, {}
}

@(private)
add :: proc(buf: ^[dynamic]u8, parts: ..string) -> bool {
	for part in parts {
		if _, err := append(buf, part); err != nil {return false}
	}
	return true
}

@(private)
zeros :: proc(c: ^Commit_Run, n: int) -> (string, bool) {
	out, err := make([]u8, n, c.r.a)
	if err != nil {return "", false}
	for &b in out {b = '0'}
	return string(out), true
}

// Steps 8 and 9: stores the blobs and returns the index information.
@(private)
index_info :: proc(c: ^Commit_Run, env: []Env_Pair, states: []File_State) -> (info: []u8, p: Problem) {
	r := c.r
	files := c.in_.files
	stdin := make([dynamic]u8, r.a)
	for path, i in files {
		if !states[i].present {continue}
		if !add(&stdin, "./", path, "\n") {return nil, refuse(.Memory)}
	}
	hashes := ""
	if len(stdin) > 0 {
		end := git_run(r, {"hash-object", "-w", "--no-filters", "--stdin-paths"}, stdin[:], env, .Normal)
		if q := check(end); q.kind != .Go {return nil, q}
		hashes = string(end.out)
	}
	zero, ok := zeros(c, int(c.parent.n))
	if !ok {return nil, refuse(.Memory)}
	lines := make([dynamic]u8, r.a)
	for path, i in files {
		s := &states[i]
		mode, hash := "0", zero
		if s.present {
			// Examined again: what was hashed is what was examined.
			seen, found := look(r.h.repo, path)
			if found != .Found || seen != s.seen {return nil, refuse(.Changed)}
			at := strings.index_byte(hashes, '\n')
			if at < 0 {return nil, refuse(.Git)}
			hash, hashes = hashes[:at], hashes[at + 1:]
			if _, good := gs.oid_parse(hash); !good || len(hash) != int(c.parent.n) {return nil, refuse(.Git)}
			switch {
			case c.repo.config.filemode: mode = "100755" if s.seen.mode & 0o100 != 0 else "100644"
			case s.tracked && s.mode != "": mode = s.mode
			case: mode = "100644"
			}
		} else {
			if _, found := look(r.h.repo, path); found != .Missing {return nil, refuse(.Changed)}
		}
		if !add(&lines, mode, " ", hash, "\t", path, "\x00") {return nil, refuse(.Memory)}
	}
	if hashes != "" {return nil, refuse(.Git)}
	return lines[:], {} // safety: the array belongs to the call arena, which releases it whole
}

// Step 11: the candidate commit object. No ref moves.
@(private)
candidate :: proc(c: ^Commit_Run, env: []Env_Pair) -> (commit: gs.Oid, p: Problem) {
	r := c.r
	tree_end := git_run(r, {"write-tree"}, nil, env, .Normal)
	if q := check(tree_end); q.kind != .Go {return {}, q}
	tree, ok := one_line(tree_end.out)
	if _, good := gs.oid_parse(tree); !ok || !good {return {}, refuse(.Git)}
	date_buf: [32]u8
	digits := strconv.write_int(date_buf[:], c.at.now_s, 10)
	date, ok2 := concat(c, "@", digits, " +0000")
	message, ok3 := concat(c, c.in_.message, "\n")
	if !ok2 || !ok3 {return {}, refuse(.Memory)}
	who := [?]Env_Pair{
		{"GIT_AUTHOR_NAME", c.repo.config.name}, {"GIT_AUTHOR_EMAIL", c.repo.config.email}, {"GIT_AUTHOR_DATE", date},
		{"GIT_COMMITTER_NAME", c.repo.config.name}, {"GIT_COMMITTER_EMAIL", c.repo.config.email},
		{"GIT_COMMITTER_DATE", date},
	}
	end := git_run(r, {"commit-tree", tree, "-p", gs.oid_text(&c.parent)}, transmute([]u8)message, who[:], .Normal)
	if q := check(end); q.kind != .Go {return {}, q}
	line, ok4 := one_line(end.out)
	oid, good := gs.oid_parse(line)
	if !ok4 || !good || oid.n != c.parent.n {return {}, refuse(.Git)}
	return oid, {}
}

@(private)
render :: proc(c: ^Commit_Run, hash: gs.Oid, already: bool) -> (int, Problem) {
	hash := hash
	n, ok := gs.render_commit(c.out, c.branch, gs.oid_text(&hash), c.in_.message, c.in_.files, already)
	if !ok {return 0, refuse(.Too_Large)}
	return n, {}
}

// Brings the real index in step with `commit` as one transaction under git's own
// index lock. A private copy of the index as it is now is edited: with `later`
// by the two tree merge from the commit's parent, otherwise by `info`, after the
// listed entries proved to be still `listing`. Then HEAD and the branch are
// locked as git locks them, HEAD must still name c.branch at that commit, and
// the copy is installed. A foreign lock, a switched branch, a moved tip or a
// changed entry leaves the index as it is. The commit exists in every case, so
// c.made holds it before anything can fail.
@(private)
sync_index :: proc(c: ^Commit_Run, commit: gs.Oid, later: bool, listing, info: []u8) -> Problem {
	c.made = commit
	// lifetime: borrows c.made, which outlives every use of text.
	text := gs.oid_text(&c.made)
	index, ok1 := concat(c, c.repo.git_dir, "/index")
	lock, ok2 := concat(c, c.repo.git_dir, "/index.lock")
	next, ok3 := concat(c, c.repo.git_dir, "/noko-sync-", c.at.token)
	next_lock, ok4 := concat(c, next, ".lock")
	parent, ok5 := concat(c, text, "^1")
	head_lock, ok6 := concat(c, c.repo.git_dir, "/HEAD.lock")
	ref_lock, ok7 := concat(c, c.repo.common_dir, "/", c.branch, ".lock")
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 || !ok7 {return refuse(.Index_Not_Updated)}
	held, taken := index_lock_take(index, lock)
	if !taken {return refuse(.Index_Not_Updated)}
	defer index_lock_release(&held)
	// Settlement: cancel is ignored and the file work has its own limit, so an
	// attempted update is never abandoned half way.
	control := Copy_Control{begun = start_tick(), limit = gs.SETTLE_MS * time.Millisecond}
	control.probe, control.probe_ctx = c.r.probe, c.r.probe_ctx
	control.write, control.write_ctx = c.r.write, c.r.write_ctx
	// A lock at the scratch name belongs to another writer and stays.
	if claim_copy_index(index, next, next_lock, &control) != .Done {return refuse(.Index_Not_Updated)}
	defer remove_stale_private(next, next_lock, c.r.probe, c.r.probe_ctx)
	env := [?]Env_Pair{{"GIT_INDEX_FILE", next}}
	if !later {
		current, s := listed_entries(c, env[:], .Settle)
		if s.kind == .Lost {return s}
		if s.kind != .Go || string(current) != string(listing) {return refuse(.Index_Not_Updated)}
	}
	at_cut(c.r, .Index_Compared)
	end: Git_End
	if later {
		end = git_run(c.r, {"read-tree", "-m", "-i", parent, text}, nil, env[:], .Settle)
	} else {
		end = git_run(c.r, {"update-index", "-z", "--index-info"}, info, env[:], .Settle)
	}
	if end.status == .Lost {return {kind = .Lost}}
	if end.status != .Ok {return refuse(.Index_Not_Updated)}
	// Neither lock is waited for, so the order cannot deadlock with git.
	head_held, head_taken := ref_lock_take(c.repo.git_dir, head_lock)
	if !head_taken {return refuse(.Index_Not_Updated)}
	defer index_lock_release(&head_held)
	ref_held, ref_taken := ref_lock_take(c.repo.common_dir, ref_lock)
	if !ref_taken {return refuse(.Index_Not_Updated)}
	defer index_lock_release(&ref_held)
	branch, tip, h := head(c.r, c.repo, .Settle)
	if h.kind == .Lost {return h}
	if h.kind != .Go || branch != c.branch || tip != commit {return refuse(.Index_Not_Updated)}
	at_cut(c.r, .Refs_Held)
	if !index_lock_owned(&head_held) || !index_lock_owned(&ref_held) || !index_lock_install(&held, next, &control) {
		return refuse(.Index_Not_Updated)
	}
	return {}
}

// The texts of the ref transaction, all in the call arena.
@(private)
Update_Request :: struct {message, transaction, revision: string}

// Both ids are borrowed from live values and copied by the concatenations, so a
// failed allocation leaves no request at all, never one with an empty id.
@(private)
update_request :: proc(c: ^Commit_Run, commit: ^gs.Oid) -> (u: Update_Request, ok: bool) {
	message := concat(c, "noko-git-step:", c.at.token) or_return
	transaction := concat(c, "start\x00option no-deref\x00update ", c.branch, "\x00", gs.oid_text(commit), "\x00",
		gs.oid_text(&c.parent), "\x00prepare\x00commit\x00") or_return
	revision := concat(c, c.branch, "^{commit}") or_return
	return {message, transaction, revision}, true
}

// A later attempt that found the ticket's commit makes no private index, so it
// clears the one a kill left, before a sync that may refuse or expire. The names
// are built without memory and a cleanup that cannot proceed changes nothing, so
// it never replaces the outcome of the step.
@(private)
clear_private_index :: proc(c: ^Commit_Run) {
	// lifetime: both names borrow buf until remove_stale_private returns.
	buf: [2100]u8
	n, named := join_into(buf[:], 0, c.repo.git_dir, "/noko-index-", c.at.token)
	if !named {return}
	m, locked := join_into(buf[:], n, ".lock")
	if !locked {return}
	remove_stale_private(string(buf[:n]), string(buf[:m]), c.r.probe, c.r.probe_ctx)
}

// Steps 4 to 17 once reconciliation said that no commit of this ticket exists.
@(private)
prepare_and_update :: proc(c: ^Commit_Run) -> (n: int, p: Problem) {
	r := c.r
	// Step 4: the result must fit with the longer status before anything is
	// written.
	placeholder, ok := zeros(c, int(c.parent.n))
	if !ok {return 0, refuse(.Memory)}
	if _, fits := gs.render_commit(c.out, c.branch, placeholder, c.in_.message, c.in_.files, true); !fits {
		return 0, refuse(.Too_Large)
	}
	index, ok1 := concat(c, c.repo.git_dir, "/index")
	lock, ok2 := concat(c, c.repo.git_dir, "/index.lock")
	private, ok3 := concat(c, c.repo.git_dir, "/noko-index-", c.at.token)
	private_lock, ok4 := concat(c, private, ".lock")
	if !ok1 || !ok2 || !ok3 || !ok4 {return 0, refuse(.Memory)}
	if exists(lock) {return 0, refuse(.Locked)}
	shared := git_run(r, {"rev-parse", "--shared-index-path"}, nil, nil, .Normal)
	if q := check(shared); q.kind != .Go {return 0, q}
	if len(strings.trim_space(string(shared.out))) != 0 {return 0, refuse(.Index)}
	control := Copy_Control{begun = r.begun, limit = gs.STEP_MS * time.Millisecond, cancelled = r.h.cancelled, ctx = r.h.ctx}
	control.probe, control.probe_ctx = r.probe, r.probe_ctx
	control.write, control.write_ctx = r.write, r.write_ctx
	#partial switch claim_copy_index(index, private, private_lock, &control) {
	case .Done:
	case .Stopped: return 0, {kind = .Stopped}
	case .Expired: return 0, refuse(.Timeout)
	case .Contested: return 0, refuse(.Locked)
	case: return 0, refuse(.Index)
	}
	defer remove_stale_private(private, private_lock, r.probe, r.probe_ctx)
	env := [?]Env_Pair{{"GIT_INDEX_FILE", private}}
	parent := gs.oid_text(&c.parent) // lifetime: borrows c.parent, which outlives the call

	states, listing, s1 := examine(c, env[:], parent)
	if s1.kind != .Go {return 0, s1}
	info, s2 := index_info(c, env[:], states)
	if s2.kind != .Go {return 0, s2}
	update := git_run(r, {"update-index", "-z", "--index-info"}, info, env[:], .Normal)
	if q := check(update); q.kind != .Go {return 0, q}
	// Step 10: exactly the listed files change.
	changed, q := index_names(c, parent, env[:])
	if q.kind != .Go {return 0, q}
	if len(changed) != len(c.in_.files) {return 0, refuse(.Unchanged)}
	for name in changed {
		if _, listed := index_of(c.in_.files, name); !listed {return 0, refuse(.Unchanged)}
	}
	commit, s3 := candidate(c, env[:])
	if s3.kind != .Go {return 0, s3}
	// Step 12: rendered before any ref moves.
	size, s4 := render(c, commit, false)
	if s4.kind != .Go {return 0, s4}

	// Step 13.
	at_cut(r, .Before_Update)
	branch, tip, h := head(r, c.repo, .Normal)
	if h.kind == .Refuse && (h.reason == .Detached || h.reason == .No_Commit) {return 0, refuse(.Moved)}
	if h.kind != .Go {return 0, h}
	if branch != c.branch || tip != c.parent {return 0, refuse(.Moved)}
	if cancel_seen(r) {return 0, {kind = .Stopped}}

	// Step 14. The request is whole before the update counts as attempted.
	update_texts, built := update_request(c, &commit)
	if !built {return 0, refuse(.Memory)}
	c.updating = true
	moved := git_run(r, {"update-ref", "--create-reflog", "-m", update_texts.message, "--stdin", "-z"},
		transmute([]u8)update_texts.transaction, nil, .Settle)
	if moved.status == .Lost {return 0, {kind = .Lost}}
	at_cut(r, .After_Update)

	// Step 15.
	now, tip_problem := rev_of(r, c.repo, update_texts.revision, .Settle, .Git)
	found: Scan
	scan_problem: Problem
	if tip_problem.kind == .Go {
		found, scan_problem = scan(c, .Settle)
	}
	observed := tip_problem.kind == .Go && scan_problem.kind == .Go && found.ok
	if observed {
		if s := relate(c, &found, now, .Settle); s.kind != .Go {observed = false}
	}
	seen := gs.Updated{
		observed         = observed,
		tip_is_candidate = observed && now == commit,
		own_contained    = found.contained,
		own_at_tip       = found.at_tip,
		update_failed    = moved.status != .Ok,
		tip_is_parent    = observed && now == c.parent,
	}
	switch gs.after_update(seen) {
	case .Sync_Candidate:
		// The listed entries of the real index are still what step 6 saw.
		if unsynced := sync_index(c, commit, false, listing, info); unsynced.kind != .Go {return 0, unsynced}
		at_cut(r, .After_Sync)
		return size, {}
	case .Sync_Own:
		if s := sync_index(c, found.chosen, true, nil, nil); s.kind != .Go {return 0, s}
		at_cut(r, .After_Sync)
		return render(c, found.chosen, found.chosen != commit)
	case .Done_Own:
		return render(c, found.chosen, found.chosen != commit)
	case .Ref_Update: return 0, refuse(.Ref_Update)
	case .Moved:      return 0, refuse(.Moved)
	case .Lost:       return 0, {kind = .Lost}
	}
	return 0, {kind = .Lost}
}

@(private)
commit_steps :: proc(c: ^Commit_Run) -> (n: int, p: Problem) {
	r := c.r
	// Step 1 and 2: the user may have changed the repository since preflight.
	repo, s0 := admit_repository(r, .Normal)
	if s0.kind != .Go {return 0, s0}
	c.repo = repo
	if q := identity_problem(c.repo); q.kind != .Go {return 0, q}
	branch, tip, h := head(r, c.repo, .Normal)
	if h.kind != .Go {return 0, h}
	c.branch, c.parent = branch, tip
	// Step 3.
	found, s5 := scan(c, .Normal)
	if s5.kind != .Go {return 0, s5}
	if found.ok {
		if q := relate(c, &found, tip, .Normal); q.kind != .Go {return 0, q}
	}
	return act_on(c, &found)
}

// What before_commit says to do with what scan and relate showed.
@(private)
act_on :: proc(c: ^Commit_Run, found: ^Scan) -> (n: int, p: Problem) {
	decision := gs.before_commit({
		scan_ok = found.ok, elsewhere = found.elsewhere, entry = found.entry, contained = found.contained,
		at_tip = found.at_tip, tip_is_parent = found.tip_is_parent, repeated = c.at.repeated,
	})
	switch decision {
	case .Refuse: return 0, refuse(.Git)
	case .Lost:   return 0, {kind = .Lost}
	case .Prepare:
		c.known = true
		return prepare_and_update(c)
	case .Sync, .Done:
		// The ticket's commit exists.
		c.known = true
		clear_private_index(c)
		if decision == .Sync {
			if q := sync_index(c, found.chosen, true, nil, nil); q.kind != .Go {return 0, q}
			at_cut(c.r, .After_Sync)
		}
		return render(c, found.chosen, true)
	}
	return 0, {kind = .Lost}
}

// The outcome of the steps, with the evidence of a refusal in out. Allocates
// nothing, so the hash of an existing commit is reported also without memory.
@(private)
conclude :: proc(c: ^Commit_Run, size: int, p: Problem, out: []u8) -> (int, Outcome) {
	if p.kind == .Go {return size, .Done}
	// lifetime: borrows c.made until finish has copied it into out.
	evidence_commit := gs.oid_text(&c.made) if p.kind == .Refuse && p.reason == .Index_Not_Updated else ""
	// The commit exists, so the failure is definite also before reconciliation
	// was marked as known.
	return finish(c.r, c.at, .Commit, p, c.known || evidence_commit != "", c.updating, out, evidence_commit)
}

// out holds the result for Done and the evidence for Refused.
commit :: proc(h: ^Host, at: Attempt, in_: gs.Commit_Input, out: []u8) -> (n: int, o: Outcome) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, h.a, h.a)
	defer mem.dynamic_arena_destroy(&arena)
	r := Run{h = h, a = mem.dynamic_arena_allocator(&arena), begun = start_tick(), write = h.write, write_ctx = h.ctx}
	c := Commit_Run{r = &r, at = at, in_ = in_, out = out[:min(len(out), gs.MAX_RESULT)]}
	size, p := commit_steps(&c)
	return conclude(&c, size, p, out)
}
