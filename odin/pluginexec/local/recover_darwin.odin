#+build darwin
// Durable intents of catalog installs and their reconciliation after a cut.
// Intents and project receipts live in the user's own store, so a project's
// files can neither create an intent nor give one a release, and neither folder
// is read for trust. Every decision is px.decide_recovery over what the stores
// show under both locks; a stage is never read. Every acquisition reconciles
// before it decides about a duplicate or a serial, and records its own intent
// before its first effect. Contract: docs/migration/noko-legacy-plugin-exec-acquire.md
package pluginexec_local

import "base:runtime"
import "core:crypto/sha2"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import px ".."
import reg "../../pluginregistry"
import "../../renameexcl"

// One pending install per store and plugin.
@(private)
INTENTS_DIR :: "serial-intents"
// The release a project publication was made from; a user publication has its
// verified sidecar.
@(private)
RECEIPTS_DIR :: "serial-receipts"
@(private)
INTENT_SUFFIX :: ".intent"
// Where an intent is while it is being removed. A file left there is still a
// pending intent of its key: it is reconciled and nothing new is persisted.
@(private)
CAPTURE_SUFFIX :: ".capture"

// What one reconciliation did with the intents it found.
@(private)
Serial_Recovery :: struct {
	advanced, settled, abandoned: int, // these intents are gone
	kept:                         int, // these stay, each named in the diagnostics
	unconfirmed:                  int, // removed, and a crash may bring them back
}

// What a caller needs to know about the pending intents before it goes on.
@(private)
Serial_Question :: struct {
	registry_id: string, // empty when the operation raises no watermark
	root_path:   string, // the installation it would make; empty when not yet known
	read_only:   bool, // a dry run: judge, change and remove nothing
}

// The user store of a caller that already holds its transaction lock.
// lifetime: the descriptor is the caller's and stays open for the call.
@(private)
Locked_Store :: struct {
	fd: posix.FD,
}

@(private)
Serial_Answer :: struct {
	blocked: bool, // an intent that stays bears on the question
	floor:   u64, // the watermark of registry_id that a reconciliation would reach
}

@(private)
UNRESOLVED_INSTALL :: "an earlier plugin install is unresolved; nothing was installed"
@(private)
UNCHECKED_INSTALLS :: "pending plugin installs could not be checked; nothing was installed"

// What became of the intent file that was judged.
@(private)
Clearance :: enum u8 {
	Unknown, // where it is could not be established
	Retained, // a file stays under the returned name
	Unsynced, // removed, the folder sync failed
	Cleared,
}

// The name both files of one installation path share.
@(private)
intent_stem :: proc(root_path: string) -> (string, bool) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)root_path)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	hex: [64]u8
	for b, i in sum {
		hex[2 * i], hex[2 * i + 1] = digits[b >> 4], digits[b & 15]
	}
	stem, error := strings.clone(string(hex[:]))
	return stem, error == nil && len(stem) == len(hex)
}

// The store an intent installs into: its path without "/installed/<plugin>".
// The user scope is the user store alone and the project scope never is.
// lifetime: the result borrows i.root_path.
@(private)
intent_store :: proc(i: px.Serial_Intent, home_root: string) -> (string, bool) {
	suffix, error := strings.concatenate({"/installed/", i.plugin_id})
	if error != nil || len(suffix) != len("/installed/") + len(i.plugin_id) {return "", false}
	if !strings.has_suffix(i.root_path, suffix) {return "", false}
	root := i.root_path[:len(i.root_path) - len(suffix)]
	#partial switch i.scope {
	case .User:
		return root, root == home_root
	case .Project:
		return root, root != home_root && strings.has_suffix(root, "/.noko/plugins")
	}
	return "", false
}

// A private folder of the user store whose own name is durable.
@(private)
durable_folder :: proc(home_root, name: string) -> (string, bool) {
	path, joined := walk_path(home_root, name)
	if !joined || !private_dir(path) || !sync_dir(home_root) {return "", false}
	return path, true
}

// Record what an install is about to do, under the transaction lock and before
// any of its effects. A pending intent of the same path is never replaced. False
// means the install may not start; an intent that could not be confirmed stays
// and is judged by the next reconciliation.
@(private)
persist_intent :: proc(s: ^Session, home_root: string, i: px.Serial_Intent, made: ^Object_Id = nil) -> bool {
	if _, placed := intent_store(i, home_root); !placed {return false}
	text, encoded := px.encode_intent(i)
	stem, named := intent_stem(i.root_path)
	if !encoded || !named {return false}
	folder := durable_folder(home_root, INTENTS_DIR) or_return
	name, error := strings.concatenate({stem, INTENT_SUFFIX})
	if error != nil || len(name) != len(stem) + len(INTENT_SUFFIX) {return false}
	captured, captured_error := strings.concatenate({stem, CAPTURE_SUFFIX})
	if captured_error != nil || len(captured) != len(stem) + len(CAPTURE_SUFFIX) {return false}
	capture_path := walk_path(folder, captured) or_return
	// The intent name alone is checked by the exclusive publication.
	if presence(capture_path) != .Absent {return false}
	staged: Staged_File
	defer close_staged(s, &staged)
	if !stage_file(&staged, .Intent, folder, name, text, s.env.fault) {return false}
	if commit_file(s, &staged) != .Recorded {return false}
	if made != nil {made^ = staged.id}
	return true
}

// Remove the intent this install wrote, once its watermark is recorded. What
// cannot be removed is judged, and found settled, by the next reconciliation.
@(private)
clear_persisted :: proc(s: ^Session, home_root, root_path: string, written: Object_Id) {
	cleared := Clearance.Unknown
	stem, named := intent_stem(root_path)
	leaf, error := strings.concatenate({stem, INTENT_SUFFIX})
	home, opened := open_bound_dir(home_root)
	defer if opened {posix.close(home)}
	if named && error == nil && len(leaf) == len(stem) + len(INTENT_SUFFIX) && opened {
		if folder, there := dir_at(home, INTENTS_DIR); there {
			defer posix.close(folder)
			cleared, _ = clear_intent(s, folder, stem, leaf, written)
		}
	}
	if cleared != .Cleared {
		say(s, "the install intent is left for the next recovery below: ", home_root, "/", INTENTS_DIR)
	}
}

// Keep the release a project publication is made from, bound to the exact record
// it is about to publish and the digest of the tree it installed. It confers no
// trust: nothing but reconciliation reads it.
@(private)
write_receipt :: proc(s: ^Session, home_root, store_path, root_path: string, release: ^px.Release, tree, spelled: string) -> bool {
	text, described := verified_text(release, tree, spelled, store_path)
	stem, named := intent_stem(root_path)
	if !described || !named {return false}
	folder := durable_folder(home_root, RECEIPTS_DIR) or_return
	name, error := strings.concatenate({stem, ".json"})
	if error != nil || len(name) != len(stem) + len(".json") {return false}
	return replace_file(folder, name, transmute([]u8)text, session = s, kind = .Sidecar) == .Durable
}

// What the store of an intent shows about its plugin. Both locks are held, and
// every file is reached from the two open directories, never from a path that a
// record names. Nothing is Absent or Confirmed unless the folders could be
// synced now, and a store that is unreadable is Unknown, not empty.
@(private)
publication_facts :: proc(s: ^Session, home, store: posix.FD, store_path: string, i: px.Serial_Intent) -> (facts: px.Recovery_Facts) {
	facts.scope = i.scope
	index, _, status := read_file_at(store, INDEX_NAME, reg.MAX_DOCUMENT_BYTES)
	shown := Store{root = store_path, present = true}
	#partial switch status {
	case .Missing:
		shown.document = reg.empty_document(context.allocator)
	case .Ok:
		shown.index = string(index)
		document, decoded := reg.decode(shown.index, store_path, context.allocator)
		if decoded != .Ok {return}
		shown.document = document
	case:
		return
	}
	installed, opened := dir_at(store, "installed")
	defer if opened {posix.close(installed)}
	if !opened || posix.fsync(installed) != .OK || posix.fsync(store) != .OK || (s.env.fault != nil && s.env.fault.recover_sync) {
		facts.state = .Unconfirmed
		return
	}
	record, found := find_record(&shown, i.plugin_id)
	if !found {
		facts.state = .Absent
		return
	}
	// A linked record names a folder anywhere, and a disabled one is not in use.
	if !record.enabled || record.source != .Installed || record.root_path != i.root_path {return}
	// The installed bytes are read again; the record alone says nothing of them.
	folder, there := dir_at(installed, i.plugin_id)
	if !there {return}
	defer posix.close(folder)
	if s.env.fault != nil {s.env.fault.recover_reads += 1}
	manifest, _, described := read_file_at(folder, MANIFEST_NAME, MAX_SOURCE_MANIFEST)
	if described != .Ok {return}
	files := make([dynamic]Tree_File)
	total := 0
	// Listings and paths are freed as each branch ends; only the files stay.
	if !collect_at(folder, "", 0, &files, &total, runtime.heap_allocator()) {return}
	tree, summed := tree_digest(files[:])
	if !summed {return}
	manifest_hex := hex_of(manifest)
	tree_hex, tree_error := strings.clone(string(tree[:]))
	if len(manifest_hex) != DIGEST_BYTES || tree_error != nil || len(tree_hex) != DIGEST_BYTES {return}
	facts.state = .Confirmed
	facts.root_path = record.root_path
	facts.manifest_sha256 = manifest_hex if manifest_hex == record.digest else ""
	facts.tree_sha256 = tree_hex

	name := i.plugin_id
	kind := "verified-releases"
	if i.scope == .Project {
		stem, stemmed := intent_stem(i.root_path)
		if !stemmed {return}
		name, kind = stem, RECEIPTS_DIR
	}
	leaf, leaf_error := strings.concatenate({name, ".json"})
	if leaf_error != nil || len(leaf) != len(name) + len(".json") {return}
	evidences, held := dir_at(home, kind)
	if !held {return}
	defer posix.close(evidences)
	if posix.fsync(evidences) != .OK {return}
	data, _, read := read_file_at(evidences, leaf, reg.MAX_DOCUMENT_BYTES)
	if read != .Ok {return}
	// lifetime: the identity views the arena of this operation.
	evidence, decoded := reg.decode_verified(string(data), store_path, context.allocator)
	if decoded != .Ok || evidence.tree_digest != tree_hex {return}
	same, compared := reg.same_record(shown.index, record, string(data), &evidence.record, context.allocator)
	if compared != .Ok || !same {return}
	facts.release, facts.release_known = evidence.identity, true
	return
}

// Delete only the file that was judged, read as leaf of the intent folder. It is
// first moved to the capture name of its key; whatever else was moved goes back
// while the intent name is free and otherwise stays captured. at is the name a
// file stays under.
@(private)
clear_intent :: proc(s: ^Session, folder: posix.FD, stem, leaf: string, judged: Object_Id) -> (out: Clearance, at: string) {
	captured, error := strings.concatenate({stem, CAPTURE_SUFFIX})
	if error != nil || len(captured) != len(stem) + len(CAPTURE_SUFFIX) {return .Retained, leaf}
	from, from_error := strings.clone_to_cstring(leaf)
	to, to_error := strings.clone_to_cstring(captured)
	if from_error != nil || to_error != nil || from == nil || to == nil {return .Retained, leaf}
	if leaf != captured {
		reached(s.env.fault, .Before_Capture)
		if !renameexcl.rename(folder, from, folder, to) {
			if pxl_errno()^ == ENOENT {return .Unknown, ""}
			return .Retained, leaf
		}
		reached(s.env.fault, .After_Capture)
	}
	if !is_object(folder, to, judged) {
		info: posix.stat_t
		if posix.fstatat(folder, to, &info, {.SYMLINK_NOFOLLOW}) != .OK {return .Unknown, ""}
		if leaf == captured || !renameexcl.rename(folder, to, folder, from) {return .Retained, captured}
		// Where it is does not depend on the sync: the capture name is read too.
		_ = posix.fsync(folder)
		return .Retained, leaf
	}
	if (s.env.fault != nil && s.env.fault.disposal) || posix.unlinkat(folder, to, {}) != .OK {return .Retained, captured}
	if posix.fsync(folder) != .OK || (s.env.fault != nil && s.env.fault.clear_sync) {return .Unsynced, ""}
	return .Cleared, ""
}

// Replace the watermarks with one registry raised. Only a synced and confirmed
// file of the held user store counts.
@(private)
advance_serial :: proc(s: ^Session, home_root: string, home: posix.FD, serials: Serials, registry_id: string, serial: u64) -> bool {
	text, rendered := render_serials(serials, registry_id, serial, context.allocator)
	if !rendered {return false}
	staged: Staged_File
	defer close_staged(s, &staged)
	fault := s.env.fault
	if !stage_file(&staged, .Serial, home_root, SERIALS_NAME, text, fault) {return false}
	// The rename is relative to the folder the stage opened.
	if !same_object(staged.home, home) {return false}
	return commit_file(s, &staged, fault != nil && fault.serial_rename, fault != nil && fault.serial_sync) == .Recorded
}

// Name an intent that stays. It bears on a question about its registry or its
// installation; one whose release cannot be learned bears on every registry.
@(private)
keep_intent :: proc(
	s: ^Session,
	q: Serial_Question,
	report: ^Serial_Recovery,
	answer: ^Serial_Answer,
	why, path, leaf: string,
	intent: Maybe(px.Serial_Intent) = nil,
) {
	report.kept += 1
	say(s, "catalog serial recovery kept an intent (", why, "): ", path)
	if known, decoded := intent.?; decoded {
		if q.registry_id != "" && known.registry_id == q.registry_id {answer.blocked = true}
		if q.root_path != "" && known.root_path == q.root_path {answer.blocked = true}
		return
	}
	if q.registry_id != "" {answer.blocked = true}
	if q.root_path == "" {return}
	// Its name alone says which installation it is for.
	stem, named := intent_stem(q.root_path)
	if !named || strings.has_prefix(leaf, stem) {answer.blocked = true}
}

// The first pending intent or capture that records an installation in store, or
// that cannot be judged, so it may. It is asked before a store that is not laid
// out is made: an empty store at that path would show every publication recorded
// for it as never made. It reads under the held user store and changes nothing.
// Empty with ok means none. ok is false when the pending intents could not be
// established; evidence then names what could not be read.
// lifetime: home is the caller's and stays open for the call. evidence is in
// context.allocator or borrows home_root.
@(private)
awaiting_store :: proc(home_root: string, home: posix.FD, store: string) -> (evidence: string, ok: bool) {
	folder, found := descend(home, INTENTS_DIR)
	#partial switch found {
	case .Missing:
		return "", true
	case .Failed:
		return home_root, false
	}
	defer posix.close(folder)
	folder_path := walk_path(home_root, INTENTS_DIR) or_else home_root
	names, listed := list_at(folder)
	if !listed {return folder_path, false}
	defer drop_names(names)
	prefix, error := strings.concatenate({store, "/installed/"})
	if error != nil || len(prefix) != len(store) + len("/installed/") {return folder_path, false}
	for leaf in names {
		// Holders of stages start with a dot and are no evidence.
		if strings.has_prefix(leaf, ".") {continue}
		if !strings.has_suffix(leaf, INTENT_SUFFIX) && !strings.has_suffix(leaf, CAPTURE_SUFFIX) {continue}
		data, _, status := read_file_at(folder, leaf, px.MAX_INTENT_BYTES)
		intent, decoded := px.decode_intent(data)
		if status != .Ok || !decoded {
			return walk_path(folder_path, leaf) or_else folder_path, false
		}
		if strings.has_prefix(intent.root_path, prefix) {return walk_path(folder_path, leaf) or_else folder_path, true}
	}
	return "", true
}

// Judge one intent or captured intent under the transaction lock. Everything it
// reads lives in context.allocator, which the caller empties after the call;
// only counters, the answer and copied diagnostics leave it.
// lifetime: home and folder are the caller's and stay open for the call.
@(private)
recover_one :: proc(
	s: ^Session,
	home_root, folder_path: string,
	home, folder: posix.FD,
	leaf: string,
	q: Serial_Question,
	report: ^Serial_Recovery,
	answer: ^Serial_Answer,
) {
	path, joined := walk_path(folder_path, leaf)
	if !joined {
		keep_intent(s, q, report, answer, "out of memory", folder_path, leaf)
		return
	}
	judged: Object_Id
	data, mode, status := read_file_at(folder, leaf, px.MAX_INTENT_BYTES, &judged)
	if status != .Ok || mode & 0o777 != 0o600 {
		keep_intent(s, q, report, answer, "unreadable", path, leaf)
		return
	}
	intent, decoded := px.decode_intent(data)
	stem, named := intent_stem(intent.root_path)
	suffix := CAPTURE_SUFFIX if strings.has_suffix(leaf, CAPTURE_SUFFIX) else INTENT_SUFFIX
	if !decoded || !named || !strings.has_prefix(leaf, stem) || len(leaf) != len(stem) + len(suffix) {
		keep_intent(s, q, report, answer, "damaged", path, leaf)
		return
	}
	store_path, placed := intent_store(intent, home_root)
	if !placed {
		keep_intent(s, q, report, answer, "names no store", path, leaf, intent)
		return
	}
	// Neither a link in place of a folder of the store nor a missing store is
	// followed or made.
	store, there := open_bound_dir(store_path)
	if !there {
		keep_intent(s, q, report, answer, "its store is not there", path, leaf, intent)
		return
	}
	defer posix.close(store)
	index_lock, locked := lock_at(store, INDEX_LOCK)
	if !locked {
		keep_intent(s, q, report, answer, "plugin store is busy or has no lock", path, leaf, intent)
		return
	}
	defer unlock(index_lock)
	reached(s.env.fault, .Store_Bound)

	facts := publication_facts(s, home, store, store_path, intent)
	serial_data, serial_mode, serial_status := read_file_at(home, SERIALS_NAME, MAX_SERIALS_BYTES)
	serials, known := parse_serials(serial_data, serial_mode, serial_status)
	if known {facts.serial_known, facts.recorded_serial = true, serials[intent.registry_id]}
	if !still_at(store_path, store) || !still_at(home_root, home) {
		keep_intent(s, q, report, answer, "its store changed", path, leaf, intent)
		return
	}
	decision, serial := px.decide_recovery(intent, facts)
	count: ^int
	switch decision {
	case .Blocked:
		keep_intent(s, q, report, answer, "evidence is missing", path, leaf, intent)
		return
	case .Mismatch:
		keep_intent(s, q, report, answer, "what is installed differs", path, leaf, intent)
		return
	case .Advance:
		if intent.registry_id == q.registry_id {answer.floor = max(answer.floor, serial)}
		if q.read_only {return}
		if !advance_serial(s, home_root, home, serials, intent.registry_id, serial) {
			keep_intent(s, q, report, answer, "the catalog serial is not confirmed", path, leaf, intent)
			return
		}
		count = &report.advanced
	case .Settled:
		if q.read_only {return}
		// The recorded file may stem from a transfer that was never synced.
		if posix.fsync(home) != .OK {
			keep_intent(s, q, report, answer, "the catalog serial is not confirmed", path, leaf, intent)
			return
		}
		count = &report.settled
	case .Abandoned:
		if q.read_only {return}
		count = &report.abandoned
	}
	cleared, at := clear_intent(s, folder, stem, leaf, judged)
	// The serial is recorded by now, so a file that stays bears on its path alone.
	path_only := Serial_Question{root_path = q.root_path}
	switch cleared {
	case .Cleared:
		count^ += 1
	case .Unsynced:
		report.unconfirmed += 1
		say(s, "catalog serial recovery removed an intent and could not confirm it: ", path)
	case .Retained:
		left := walk_path(folder_path, at) or_else folder_path
		keep_intent(s, path_only, report, answer, "it could not be removed", left, leaf, intent)
	case .Unknown:
		keep_intent(s, path_only, report, answer, "its location is unconfirmed, check", folder_path, leaf, intent)
	}
}

// Reconcile every pending intent with what the stores show, captures first.
// With none it takes no lock and writes nothing. ok is false when the pending
// intents could not be established, so nothing is known about them: a user store
// that is reached through a link or cannot be opened is such a case, and only a
// folder that is not there holds no intent. home_root is used as it is spelled
// and never resolved again. A caller that holds the transaction lock passes the
// store it locked. Watermarks only ever rise, and running it again is safe. The
// caller holds no index lock.
@(private)
reconcile :: proc(s: ^Session, home_root: string, q: Serial_Question, locked: Maybe(Locked_Store) = nil) -> (report: Serial_Recovery, answer: Serial_Answer, ok: bool) {
	held, bound := locked.?
	home := held.fd
	if !bound {
		found: Descent
		home, found = walk_dir(home_root)
		#partial switch found {
		case .Missing:
			ok = true
			return
		case .Failed:
			say(s, "the user plugin store is not a readable folder without links: ", home_root)
			return
		}
	}
	defer if !bound {posix.close(home)}
	folder, found := descend(home, INTENTS_DIR)
	#partial switch found {
	case .Missing:
		ok = true
		return
	case .Failed:
		say(s, "the pending install folder cannot be opened below: ", home_root)
		return
	}
	defer posix.close(folder)
	transaction := posix.FD(-1)
	defer unlock(transaction)
	if !bound {
		taken: bool
		transaction, taken = lock_at(home, TRANSACTION_LOCK)
		if !taken {
			say(s, "plugin store is busy or has no lock")
			return
		}
	}
	folder_path := walk_path(home_root, INTENTS_DIR) or_return
	info: posix.stat_t
	if posix.fstat(folder, &info) != .OK || mode_of(info) & 0o777 != 0o700 || u32(info.st_uid) != u32(posix.geteuid()) {
		return
	}
	names := list_at(folder) or_return
	// One record is held at a time, whatever the number of intents.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return}
	defer virtual.arena_destroy(&scratch)
	// Captures first: one would block the removal of the intent of its key.
	for suffix in ([2]string{CAPTURE_SUFFIX, INTENT_SUFFIX}) {
		for leaf in names {
			// Holders of stages start with a dot and are no evidence.
			if strings.has_prefix(leaf, ".") || !strings.has_suffix(leaf, suffix) {continue}
			{
				context.allocator = virtual.arena_allocator(&scratch)
				recover_one(s, home_root, folder_path, home, folder, leaf, q, &report, &answer)
			}
			if s.env.fault != nil {s.env.fault.recover_peak = max(s.env.fault.recover_peak, virtual.arena_total_used(&scratch))}
			virtual.arena_free_all(&scratch)
		}
	}
	ok = true
	return
}

@(private)
recover_serials :: proc(s: ^Session, home_root: string) -> (report: Serial_Recovery, ok: bool) {
	report, _, ok = reconcile(s, home_root, {})
	return
}

// The reconciliation every acquisition makes before it decides anything. A
// problem refuses it; floor raises the watermark a dry run compares with.
@(private)
pending_refusal :: proc(s: ^Session, home_root: string, q: Serial_Question, locked: Maybe(Locked_Store) = nil) -> (floor: u64, problem: string) {
	_, answer, ok := reconcile(s, home_root, q, locked)
	if !ok {return 0, UNCHECKED_INSTALLS}
	if answer.blocked {return 0, UNRESOLVED_INSTALL}
	return answer.floor, ""
}

// Records the watermarks of published installs before a duplicate is refused.
// What stays unresolved is judged and named again by an acquisition.
@(private)
settle_pending :: proc(s: ^Session, home_root: string) {
	mark := len(s.diag.buf)
	_, _, _ = reconcile(s, home_root, {})
	resize(&s.diag.buf, mark)
}
