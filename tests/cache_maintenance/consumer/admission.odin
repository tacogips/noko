// What admission refuses before anything changes, what its copies and the
// maintenance lookups report when they fail, and reconciliation of many rows.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import cache "../../../odin/cache"

// `{"value":1}` 11, a key and a scope of one byte and the row overhead 512.
SHORT_CHARGE :: i64(525)

// A counter behind what its rows show would issue a revision again.
regressed_counter :: proc(root: string) {
	store := subdir(root, "counter")
	first, e1 := exchange_once(store, nil)
	check(e1 == .None, "first exchange")

	alter(store, "cache", "UPDATE cache_policy SET sequence=0")
	before := durable(store, "cache")
	_, again := exchange_once(store, first)
	check(again == .Foreign_Database, "a regressed counter is refused")
	check(durable(store, "cache") == before, "neither the row nor the sequence moved")
	// The exchange revision alone shows it too.
	alter(store, "cache", "UPDATE cache_entries SET access_seq=0")
	_, again = exchange_once(store, first)
	check(again == .Foreign_Database, "an exchange revision ahead of the counter")

	alter(store, "cache", "UPDATE cache_entries SET access_seq=1", "UPDATE cache_policy SET sequence=1")
	second, e2 := exchange_once(store, first)
	check(e2 == .None && second != first, "the restored counter gives a new revision")
	_, stale := exchange_once(store, first)
	check(stale == .Revision_Conflict, "the old revision conflicts")

	// The counter is 2.
	alter(store, "cache", "UPDATE cache_entries SET access_seq=9")
	before = durable(store, "cache")
	_, ahead := store_rows(store, "cache", "scope", {entry("other")})
	check(ahead == .Foreign_Database, "a rank ahead of the counter on put")
	check(durable(store, "cache") == before, "the refused put changed nothing")
	alter(store, "cache", "UPDATE cache_entries SET access_seq=2")
	_, equal := store_rows(store, "cache", "scope", {entry("other")})
	check(equal == .None, "a rank equal to the counter")
	alter(store, "cache", "UPDATE cache_entries SET access_seq=0")
	_, zero := store_rows(store, "cache", "scope", {entry("third")})
	check(zero == .None, "zero ranks")
}

// An expiry index that constrains or misses rows is refused before the mode of
// the file is narrowed or anything is upgraded.
expiry_index :: proc(root: string) {
	store := subdir(root, "expiry-index")
	leaf := join(store.root, "c.cache.sqlite")
	_, seeded := store_rows(store, "c", "s", {entry("a")})
	check(seeded == .None, "seed row")
	for bad in ([]string {
		"CREATE UNIQUE INDEX cache_expiry ON cache_entries(fetched_ms)",
		"CREATE INDEX cache_expiry ON cache_entries(fetched_ms) WHERE byte_count>0",
		"CREATE INDEX cache_expiry ON cache_entries(fetched_ms DESC)",
	}) {
		alter(store, "c", "DROP INDEX IF EXISTS cache_expiry", bad)
		check(posix.chmod(cpath(leaf), transmute(posix.mode_t)u16(0o644)) == .OK, "widen the database")
		kept := bytes_of(leaf)
		_, err := store_rows(store, "c", "s", {entry("a")})
		check(err == .Foreign_Database, bad)
		check(bytes_of(leaf) == kept && described(leaf)[2] == 0o100644, bad)
	}
	// Without an index, then with the ordinary one, two keys share one time.
	alter(store, "c", "DROP INDEX cache_expiry")
	_, missing := store_rows(store, "c", "s", {entry("b"), entry("c")})
	check(missing == .None, "a missing index is upgraded")
	_, ordinary := store_rows(store, "c", "s", {entry("d"), entry("e")})
	check(ordinary == .None && statuses(store, "c", "s", {"b", "c", "d", "e"}) == "hit hit hit hit", "the ordinary index")
}

// A protection flag other than 0 or 1 would be skipped by eviction and counted
// as unprotected.
protection_domain :: proc(root: string) {
	for bad, i in ([]string{"2", "-1"}) {
		store := subdir(root, fmt.tprintf("protection%d", i))
		_, seeded := store_rows(store, "c", "s", {entry("a")})
		check(seeded == .None, "seed row")
		alter(store, "c", strings.concatenate({"UPDATE cache_entries SET protected=", bad}, context.temp_allocator))
		before := durable(store, "c")
		result, err := cache.get(store, "c", "s", {"a"}, NOW)
		check(err == .Foreign_Database && result.arena == nil && result.results == nil, bad)
		cache.destroy_result(&result)
		// The row is expired by then, and still not deleted.
		pruned, prune_err := cache.prune(store, "c", NOW + 86_400_000)
		check(prune_err == .Foreign_Database && pruned.arena == nil, bad)
		cache.destroy_result(&pruned)
		check(durable(store, "c") == before, "no touch and no deletion")
	}
	store := subdir(root, "protection-exact")
	_, seeded := store_rows(store, "c", "s", {entry("a", 1, true), entry("b")})
	check(seeded == .None, "seed rows")
	result, err := cache.prune(store, "c", NOW)
	check(err == .None && result.stats.protected_byte_count == SHORT_CHARGE && result.stats.byte_count == 2 * SHORT_CHARGE, "exact totals")
	cache.destroy_result(&result)
}

// Stored names and revisions outside what a put accepts reach no reply.
stored_fields :: proc(root: string) {
	long_key := strings.repeat("k", 1025, context.temp_allocator)
	long_scope := strings.repeat("s", 513, context.temp_allocator)
	for bad, i in ([]string {
		fmt.tprintf("UPDATE cache_entries SET key='%s'", long_key),
		fmt.tprintf("UPDATE cache_entries SET scope='%s'", long_scope),
		fmt.tprintf("UPDATE cache_entries SET revision='%s'", strings.repeat("g", 64, context.temp_allocator)),
		fmt.tprintf("UPDATE cache_entries SET revision='%s'", strings.repeat("a", 65, context.temp_allocator)),
		"UPDATE cache_entries SET key='a '",
		"UPDATE cache_entries SET key=x'61'",
	}) {
		store := subdir(root, fmt.tprintf("field%d", i))
		_, seeded := store_rows(store, "c", "s", {entry("a")})
		check(seeded == .None, "seed row")
		alter(store, "c", bad)
		before := durable(store, "c")
		result, err := cache.get(store, "c", "s", {"a"}, NOW)
		check(err == .Foreign_Database && result.arena == nil && result.results == nil, bad)
		cache.destroy_result(&result)
		listed, listed_err := cache.keys(store, "c", "s")
		check(listed_err == .Foreign_Database && listed.arena == nil && listed.keys == nil, bad)
		cache.destroy_keys(&listed)
		check(durable(store, "c") == before, bad)
	}

	store := subdir(root, "field-limits")
	key := strings.repeat("k", 1024, context.temp_allocator)
	scope := strings.repeat("s", 512, context.temp_allocator)
	_, seeded := store_rows(store, "c", scope, {entry(key)})
	check(seeded == .None && statuses(store, "c", scope, {key}) == "hit", "names at their limits")
	_, accented := store_rows(store, "c", "s", {entry(COMPOSED)})
	check(accented == .None && statuses(store, "c", "s", {DECOMPOSED}) == "hit", "a decomposed lookup")
}

row_count :: proc(store: cache.Store) -> string {
	db := raw_open(store, "c")
	if db == nil {
		return "unreadable"
	}
	defer raw_close(db)
	return raw(db, "SELECT count(*) FROM cache_entries")
}

// The stored revision of one row, "" for none.
revision_of :: proc(store: cache.Store, scope, key: string) -> string {
	db := raw_open(store, "c")
	if db == nil {
		return ""
	}
	defer raw_close(db)
	return raw(db, fmt.tprintf("SELECT revision FROM cache_entries WHERE scope='%s' AND key='%s'", scope, key))
}

// What one reconciliation page may ask for.
cache_page_bytes :: proc() -> int {
	return cache.RECONCILE_PAGE * 2 * (size_of(strings.Builder) + 64) + 4096
}

// Protection by key, in binary key order.
flags :: proc(store: cache.Store) -> string {
	db := raw_open(store, "c")
	if db == nil {
		return "unreadable"
	}
	defer raw_close(db)
	return raw(db, "SELECT coalesce(group_concat(line,' '),'') FROM (SELECT key||':'||protected AS line FROM cache_entries ORDER BY key)")
}

protected_count :: proc(store: cache.Store) -> string {
	db := raw_open(store, "c")
	if db == nil {
		return "unreadable"
	}
	defer raw_close(db)
	return raw(db, "SELECT count(*) FROM cache_entries WHERE protected=1")
}

// Rows of one scope under both of its spellings, references under another
// spelling of a key, and reports in stored key order with the missing ones last.
mixed_aliases :: proc(root: string) {
	store := subdir(root, "aliases")
	first, err := cache.put(store, "c", COMPOSED, {entry("a", 1, true), entry(COMPOSED, 1, true), entry("d")}, NOW)
	if err != .None || len(first.results) != 3 {
		check(false, "seed composed scope")
		cache.destroy_result(&first)
		return
	}
	accented := strings.clone(first.results[1].entry.revision, context.temp_allocator)
	plain := strings.clone(first.results[2].entry.revision, context.temp_allocator)
	cache.destroy_result(&first)
	_, other := store_rows(store, "c", DECOMPOSED, {entry("b", 1, true)})
	check(other == .None, "seed decomposed scope")

	zero := strings.repeat("0", 64, context.temp_allocator)
	references := proc(accented, plain, zero: string) -> string {
		return fmt.tprintf(`[{{"key":"%s","revision":"%s"}},{{"key":"d","revision":"%s"}},{{"key":"zz","revision":"%s"}}]`, DECOMPOSED, accented, plain, zero)
	}
	before := durable(store, "c")
	// The conflicting row is the last one scanned.
	refused, conflict := cache.reconcile(store, "c", COMPOSED, references(zero, plain, zero), NOW)
	check(conflict == .Revision_Conflict && refused.arena == nil, "a late conflict")
	cache.destroy_result(&refused)
	check(durable(store, "c") == before, "a conflict releases nothing")

	result, reconcile_err := cache.reconcile(store, "c", COMPOSED, references(accented, plain, zero), NOW)
	defer cache.destroy_result(&result)
	b := strings.builder_make(context.temp_allocator)
	for item in result.results {
		fmt.sbprintf(&b, "%s:%s ", item.key, item.status)
	}
	check(reconcile_err == .None && strings.to_string(b) == "a:released b:released d:protected zz:missing ", "reports in order")
	// é 2+2 and d 1+2 bytes of key and scope.
	check(result.stats.protected_byte_count == 527 + 526, "protected bytes")
	check(flags(store) == strings.concatenate({"a:0 b:0 d:1 ", COMPOSED, ":1"}, context.temp_allocator), "stored protection")
}

// 11000 keys of 1024 bytes, most of them escaped to six bytes each, make a reply
// over the frame only once it is encoded, after every row was released.
late_oversize :: proc(root: string) {
	store := subdir(root, "oversize")
	_, seeded := store_rows(store, "c", "s", {entry("seed")})
	check(seeded == .None, "seed row")
	alter(store, "c", "DELETE FROM cache_entries", strings.concatenate({
		"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<11000) ",
		"INSERT INTO cache_entries SELECT 's',printf('%05d',i)||replace(hex(zeroblob(509)),'0',char(1))||'z','1',1700000000000,'",
		strings.repeat("a", 64, context.temp_allocator),
		"',1,0,1 FROM n",
	}, context.temp_allocator))
	check(protected_count(store) == "11000", "seeded rows")

	result, err := cache.reconcile(store, "c", "s", `[]`, NOW)
	check(err == .Oversized && result.arena == nil && result.results == nil, "an oversized reply")
	cache.destroy_result(&result)
	check(protected_count(store) == "11000", "every release rolled back")

	// The reconciliation inside a put has no reply to fit.
	stored, put_err := cache.put(store, "c", "s", {entry("new")}, NOW, `[]`)
	check(put_err == .None && len(stored.results) == 1, "a retained reference put")
	cache.destroy_result(&stored)
	check(protected_count(store) == "0", "released without a reply")
}

// ---- needs CACHE_FAULTS

invalid_roots :: proc(root: string) {
	base := subdir(root, "roots").root
	long := strings.concatenate({base, "/made/", strings.repeat("x", 1100, context.temp_allocator)}, context.temp_allocator)
	nul := strings.concatenate({base, "/nul\x00tail"}, context.temp_allocator)
	for bad in ([]string{long, nul}) {
		store := cache.Store{root = bad}
		_, err := store_rows(store, "c", "s", {entry("a")})
		check(err == .Invalid, "an invalid root on put")
		probe := cache.Probe{fail_lookup = "c"}
		store.probe = &probe
		report, maintain_err := cache.maintain(store, {"c"}, NOW, 60_000_000_000)
		check(maintain_err == .Invalid && report.arena == nil && probe.lookups_failed == 0, "an invalid root is never looked up")
		cache.destroy_maintenance(&report)
	}
	check(described(join(base, "made")) == {} && described(join(base, "nul")) == {}, "no prefix was created")
	_, healthy := store_rows({root = join(base, "fresh/deep")}, "c", "s", {entry("a")})
	check(healthy == .None, "a valid root is created")
}

lookup_failures :: proc(root: string) {
	store := subdir(root, "lookup")
	_, seeded := store_rows(store, "ok", "s", {entry("x")})
	check(seeded == .None, "seed row")
	probe := cache.Probe{fail_lookup = "bad"}
	faulty := store
	faulty.probe = &probe
	report, err := cache.maintain(faulty, {"ok", "missing", "bad"}, NOW, 60_000_000_000)
	check(err == .None && report.status == "failed" && probe.lookups_failed == 1, "a failed lookup")
	check(report.failed_cache_count == 1 && len(report.failed_cache_ids) == 1 && report.failed_cache_ids[0] == "bad", "its id")
	check(report.skipped_cache_count == 1 && report.cache_count == 1, "the others are unaffected")
	check(report.entry_count == 1 && report.byte_count == SHORT_CHARGE && report.protected_byte_count == 0, "only the maintained totals")
	cache.destroy_maintenance(&report)

	// Given backwards, reported sorted and capped.
	ids: [36]string
	for i in 0 ..< 34 {
		ids[i] = fmt.tprintf("bad%02d", 33 - i)
	}
	ids[34], ids[35] = "ok", "missing"
	report, err = cache.maintain(faulty, ids[:], NOW, 60_000_000_000)
	check(err == .None && report.failed_cache_count == 34 && len(report.failed_cache_ids) == 32, "the first failed ids")
	for id, i in report.failed_cache_ids {
		check(id == fmt.tprintf("bad%02d", i), "sorted failed ids")
	}
	cache.destroy_maintenance(&report)
}

no_probe_left :: proc(root: string) -> bool {
	infos, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil {
		return false
	}
	for info in infos {
		if strings.has_prefix(info.name, ".probe-") {
			return false
		}
	}
	return true
}

// A database whose committed row is only in its log, with no connection open.
wal_fixture :: proc(root, name: string, clean := false, valid_log: ^string = nil) -> (store: cache.Store, ok: bool) {
	store = {root = join(root, name)}
	if posix.mkdir(cpath(store.root), transmute(posix.mode_t)u16(0o700)) != .OK {
		return
	}
	_, seeded := store_rows(store, "c", "s", {entry("a")})
	if seeded != .None {
		return
	}
	leaf := join(store.root, "c.cache.sqlite")
	wal := strings.concatenate({leaf, "-wal"}, context.temp_allocator)
	db := raw_open(store, "c")
	if db == nil {
		return
	}
	check(raw(db, "PRAGMA journal_mode=WAL") == "wal", "WAL mode")
	_ = raw(db, "PRAGMA wal_autocheckpoint=0")
	main := bytes_of(leaf)
	_ = raw(db, `UPDATE cache_entries SET payload_json='{"value":7}' WHERE key='a'`)
	frames := bytes_of(wal)
	when cache.CACHE_FAULTS {
		if valid_log != nil {
			valid_log^ = frames
			_ = raw(db, "CREATE TABLE foreign_layout (value INTEGER)")
			check(raw(db, "SELECT name FROM sqlite_master WHERE name='foreign_layout'") == "foreign_layout", "invalid WAL layout")
			frames = bytes_of(wal)
		}
	}
	raw_close(db)
	if clean {
		ok = observed(wal, false).presence == .Absent
		return
	}
	// Closing moved the frames into the database, so both are put back.
	ok = len(main) > 0 && len(frames) > 0 && plant(leaf, main, 0o600) && plant(wal, frames, 0o600)
	return
}

// A failed close of an inspection admits nothing and leaves the live files.
inspection_closes :: proc(root: string) {
	store, ready := wal_fixture(root, "closes")
	if !ready {
		check(false, "a database with a log")
		return
	}
	for site in ([]cache.Close_Site{.Header, .Copy_Source, .Copy_Target}) {
		before := cache_files(store.root)
		probe := cache.Probe{fail_close = site}
		faulty := store
		faulty.probe = &probe
		result, err := cache.get(faulty, "c", "s", {"a"}, NOW, touch = false)
		check(err == .Io && result.arena == nil && result.results == nil, fmt.tprintf("%v: %v", site, err))
		cache.destroy_result(&result)
		// The first copy stops the inspection, after both of its releases.
		copies := 0 if site == .Header else 1
		check(probe.releases[.Header] == 1 && probe.releases[.Copy_Source] == copies && probe.releases[.Copy_Target] == copies, fmt.tprintf("%v releases %v", site, probe.releases))
		check(cache_files(store.root) == before, fmt.tprintf("%v: the live files changed", site))
		check(no_probe_left(store.root), "probe copy left behind")
	}
	probe: cache.Probe
	observed := store
	observed.probe = &probe
	result, err := cache.get(observed, "c", "s", {"a"}, NOW, touch = false)
	defer cache.destroy_result(&result)
	check(err == .None && len(result.results) == 1 && result.results[0].entry.payload == `{"value":7}`, "the committed log row")
	check(probe.releases[.Header] == 1 && probe.releases[.Copy_Source] == 2 && probe.releases[.Copy_Target] == 2, "database and log were copied")
	check(no_probe_left(store.root), "probe copy left behind")
	when cache.CACHE_FAULTS {
		probe_ownership_refusals(root)
		probe_wal_variants(root)
	}
}

when cache.CACHE_FAULTS {
	Probe_Test_Leaf :: enum { Main, Wal, Shm, Journal, Extra }
	PROBE_TEST_NAMES := [Probe_Test_Leaf]string {
		.Main = "c.cache.sqlite",
		.Wal = "c.cache.sqlite-wal",
		.Shm = "c.cache.sqlite-shm",
		.Journal = "c.cache.sqlite-journal",
		.Extra = "extra",
	}

	Probe_Tamper :: enum { Plant, Plant_Wal_And_Sides, Replace_File, Replace_Stage, Late_Sidecar }

	Probe_Trial :: struct {
		name: string,
		at: cache.Probe_Step,
		action: Probe_Tamper,
		leaf: Probe_Test_Leaf,
		source_closes, target_closes: int,
		clean, maintenance, invalid_layout: bool,
		fail_close: cache.Close_Site,
	}

	Probe_Stage_Files :: [Probe_Test_Leaf]File_State

	Probe_Tampering :: struct {
		trial: Probe_Trial,
		root: string,
		stage, held, moved_file: string, // lifetime: temporary memory of the case
		replacement, displaced: File_State,
		rivals: [Probe_Test_Leaf]File_State,
		live: [4]File_State,
		empty_stage, populated_stage, handoff_main: File_State,
		populated_files: Probe_Stage_Files,
		pins, handoffs: int,
		ran: int,
		done: bool,
	}

	stage_children :: proc(path: string, count: int) -> (files: Probe_Stage_Files, ok: bool) {
		listing, err := os.read_all_directory_by_path(path, context.temp_allocator)
		present := 0
		for name, leaf in PROBE_TEST_NAMES {
			files[leaf] = observed(join(path, name), true)
			if files[leaf].presence == .Present {
				present += 1
			}
		}
		// Every listed entry must be accounted for by a present named child.
		return files, err == nil && len(listing) == count && present == count
	}

	empty_probe_stage :: proc(path: string, dir: File_State) -> bool {
		_, empty := stage_children(path, 0)
		return empty && dir.presence == .Present && dir.shape[2] == 0o040700 && dir.shape[3] == 2
	}

	private_test_file :: proc(file: File_State) -> bool {
		return file.presence == .Present && file.shape[2] == 0o100600 && file.shape[3] == 1
	}

	same_stage :: proc(dir, baseline: File_State, links: u64) -> bool {
		return dir.presence == .Present && baseline.presence == .Present &&
		       dir.shape[0] == baseline.shape[0] && dir.shape[1] == baseline.shape[1] &&
		       dir.shape[2] == baseline.shape[2] && dir.shape[3] == links
	}

	observe_stage_handoff :: proc(tamper: ^Probe_Tampering, path: string) -> bool {
		tamper.handoffs += 1
		if tamper.handoffs != 1 || tamper.pins != 1 || path != tamper.stage {
			return false
		}
		dir := observed(path, false)
		files, listed := stage_children(path, 3)
		// The Darwin fixture has two directory links plus one per child.
		if !listed || !same_stage(dir, tamper.empty_stage, 5) ||
		   !private_test_file(files[.Main]) || !private_test_file(files[.Wal]) ||
		   !private_test_file(files[.Shm]) || files[.Main].data != tamper.live[0].data ||
		   files[.Wal].data != tamper.live[1].data || files[.Shm].data != "" {
			return false
		}
		tamper.handoff_main = files[.Main]
		tamper.populated_stage, tamper.populated_files = dir, files
		return true
	}

	replace_probe_stage :: proc(tamper: ^Probe_Tampering) -> bool {
		if tamper.trial.at == .Before_Cleanup {
			dir := observed(tamper.stage, false)
			files, listed := stage_children(tamper.stage, 1)
			if !listed || !same_stage(dir, tamper.empty_stage, 3) ||
			   tamper.handoffs != 1 || tamper.handoff_main.presence != .Present ||
			   !private_test_file(files[.Main]) || files[.Main].shape != tamper.handoff_main.shape {
				return false
			}
			tamper.populated_stage, tamper.populated_files = dir, files
		}
		tamper.held = join(tamper.root, "displaced-stage")
		if observed(tamper.held, false).presence != .Absent || !moved(tamper.stage, tamper.held) {
			return false
		}
		count := 3 if tamper.trial.at == .Before_Handoff else 1
		moved_files, listed := stage_children(tamper.held, count)
		if !listed || moved_files != tamper.populated_files ||
		   observed(tamper.held, false) != tamper.populated_stage ||
		   observed(tamper.stage, false).presence != .Absent ||
		   posix.mkdir(cpath(tamper.stage), transmute(posix.mode_t)u16(0o700)) != .OK {
			return false
		}
		replacement := observed(tamper.stage, false)
		tamper.replacement = replacement
		return empty_probe_stage(tamper.stage, replacement) &&
		       replacement.shape[0] == tamper.empty_stage.shape[0] &&
		       replacement.shape[1] != tamper.empty_stage.shape[1]
	}

	plant_probe_rival :: proc(tamper: ^Probe_Tampering, leaf: Probe_Test_Leaf) -> bool {
		path := join(tamper.stage, PROBE_TEST_NAMES[leaf])
		fd := posix.open(cpath(path), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {
			return false
		}
		rival: string = RIVAL
		written := int(posix.write(fd, raw_data(rival), uint(len(rival)))) == len(rival)
		closed := posix.close(fd) == .OK
		state := observed(path, true)
		tamper.rivals[leaf] = state
		return written && closed && state.presence == .Present && state.data == RIVAL &&
		       state.shape[2] == 0o100600 && state.shape[3] == 1
	}

	tamper_probe :: proc(data: rawptr, at: cache.Probe_Step, stage: string) {
		tamper := (^Probe_Tampering)(data)
		handoff_ok := true
		if tamper.trial.action == .Replace_Stage {
			#partial switch at {
			case .After_Pin:
				tamper.pins += 1
				if tamper.pins == 1 {
					path := join(tamper.root, stage)
					dir := observed(path, false)
					if empty_probe_stage(path, dir) {
						tamper.stage, tamper.empty_stage = path, dir
					}
				}
			case .Before_Handoff:
				handoff_ok = observe_stage_handoff(tamper, join(tamper.root, stage))
			}
		}
		if at != tamper.trial.at {
			return
		}
		tamper.ran += 1
		if tamper.ran != 1 || !handoff_ok {
			return
		}
		stage_path := join(tamper.root, stage)
		if tamper.trial.action == .Replace_Stage && tamper.stage != stage_path {
			return
		}
		tamper.stage = stage_path
		tamper.held = tamper.stage
		leaf := tamper.trial.leaf
		switch tamper.trial.action {
		case .Plant:
			tamper.done = plant_probe_rival(tamper, leaf)
		case .Plant_Wal_And_Sides:
			tamper.done = plant_probe_rival(tamper, .Wal) &&
			              plant_probe_rival(tamper, .Shm) &&
			              plant_probe_rival(tamper, .Journal)
		case .Replace_File:
			path := join(tamper.stage, PROBE_TEST_NAMES[leaf])
			tamper.moved_file = join(tamper.stage, "displaced")
			tamper.displaced = observed(path, true)
			tamper.done = tamper.displaced.presence == .Present && moved(path, tamper.moved_file) &&
			              plant_probe_rival(tamper, leaf) &&
			              tamper.rivals[leaf].shape[1] != tamper.displaced.shape[1] &&
			              tamper.rivals[leaf].shape[2] == tamper.displaced.shape[2]
		case .Replace_Stage:
			tamper.done = replace_probe_stage(tamper)
		case .Late_Sidecar:
			for side in ([]Probe_Test_Leaf{.Wal, .Shm}) {
				if observed(join(tamper.stage, PROBE_TEST_NAMES[side]), false).presence == .Absent {
					tamper.done = plant_probe_rival(tamper, side)
					break
				}
			}
		}
	}

	check_probe_releases :: proc(probe: ^cache.Probe, sources, targets: int, label: string) -> bool {
		ok := probe.releases[.Header] == 1 && probe.releases[.Copy_Source] == sources && probe.releases[.Copy_Target] == targets
		check(ok, fmt.tprintf("%s releases %v", label, probe.releases))
		return ok
	}

	check_wal_readback :: proc(store: cache.Store, copies: int, label: string, payload := `{"value":7}`) {
		probe: cache.Probe
		observed_store := store
		observed_store.probe = &probe
		result, err := cache.get(observed_store, "c", "s", {"a"}, NOW, touch = false)
		defer cache.destroy_result(&result)
		check(err == .None && len(result.results) == 1 && result.results[0].entry.payload == payload,
		      fmt.tprintf("%s readback: %v", label, err))
		check_probe_releases(&probe, copies, copies, label)
		check(no_probe_left(store.root), fmt.tprintf("%s left a probe", label))
	}

	restore_probe_trial :: proc(tamper: ^Probe_Tampering) -> bool {
		if tamper.trial.action == .Replace_Stage {
			held := observed(tamper.held, false)
			replacement := observed(tamper.stage, false)
			held_ok := empty_probe_stage(tamper.held, held) && held == tamper.empty_stage
			replacement_ok := empty_probe_stage(tamper.stage, replacement) && replacement == tamper.replacement
			check(held_ok, "empty held directory was preserved")
			check(replacement_ok, "empty replacement directory was preserved")
			if !held_ok || !replacement_ok {
				return false
			}
			removed_replacement := posix.rmdir(cpath(tamper.stage)) == .OK
			removed_held := posix.rmdir(cpath(tamper.held)) == .OK
			check(removed_replacement, "remove empty replacement directory")
			check(removed_held, "remove empty held directory")
			replacement_absent := observed(tamper.stage, false).presence == .Absent
			held_absent := observed(tamper.held, false).presence == .Absent
			check(replacement_absent, "replacement directory was removed")
			check(held_absent, "held directory was removed")
			clean := no_probe_left(tamper.root)
			check(clean, "probe fixture was restored")
			return removed_replacement && removed_held && replacement_absent && held_absent && clean
		}
		for rival, leaf in tamper.rivals {
			path := join(tamper.held, PROBE_TEST_NAMES[leaf])
			now := observed(path, true)
			if rival.presence == .Present {
				check(now == rival, fmt.tprintf("%s changed at %s", PROBE_TEST_NAMES[leaf], tamper.trial.name))
			} else {
				check(now.presence == .Absent, fmt.tprintf("unexpected residue at %s", path))
			}
		}
		if tamper.moved_file != "" {
			check(observed(tamper.moved_file, true) == tamper.displaced, "displaced file was preserved")
			check(posix.unlink(cpath(tamper.moved_file)) == .OK, "restore displaced file fixture")
		}
		for rival, leaf in tamper.rivals {
			if rival.presence == .Present {
				check(posix.unlink(cpath(join(tamper.held, PROBE_TEST_NAMES[leaf]))) == .OK, "restore rival file fixture")
			}
		}
		check(posix.rmdir(cpath(tamper.held)) == .OK, "restore empty probe directory fixture")
		check(observed(tamper.held, false).presence == .Absent, "probe fixture directory was removed")
		check(no_probe_left(tamper.root), "probe fixture was restored")
		return true
	}

	probe_ownership_refusals :: proc(root: string) {
		for trial in ([]Probe_Trial{
			{name = "probe-main-collision", at = .After_Pin, leaf = .Main, source_closes = 1},
			{name = "probe-wal-collision", at = .After_Pin, action = .Plant_Wal_And_Sides, source_closes = 2, target_closes = 1},
			{name = "probe-shm-collision", at = .After_Pin, leaf = .Shm, source_closes = 2, target_closes = 2},
			{name = "probe-clean-shm-collision", at = .After_Pin, leaf = .Shm, source_closes = 1, target_closes = 1, clean = true},
			{name = "probe-journal-handoff", at = .Before_Handoff, leaf = .Journal, source_closes = 2, target_closes = 2},
			{name = "probe-shm-handoff", at = .Before_Handoff, action = .Replace_File, leaf = .Shm, source_closes = 2, target_closes = 2},
			{name = "probe-main-handoff", at = .Before_Handoff, action = .Replace_File, leaf = .Main, source_closes = 2, target_closes = 2},
			{name = "probe-wal-handoff", at = .Before_Handoff, action = .Replace_File, leaf = .Wal, source_closes = 2, target_closes = 2},
			{name = "probe-stage-handoff", at = .Before_Handoff, action = .Replace_Stage, source_closes = 2, target_closes = 2},
			{name = "probe-maintain-collision", at = .After_Pin, leaf = .Main, source_closes = 1, maintenance = true},
			{name = "probe-main-cleanup", at = .Before_Cleanup, action = .Replace_File, leaf = .Main, source_closes = 2, target_closes = 2},
			{name = "probe-late-sidecar", at = .Before_Cleanup, action = .Late_Sidecar, source_closes = 2, target_closes = 2},
			{name = "probe-stage-cleanup", at = .Before_Cleanup, action = .Replace_Stage, source_closes = 2, target_closes = 2},
			{name = "probe-close-precedence", at = .After_Pin, leaf = .Extra, source_closes = 1, target_closes = 1, fail_close = .Copy_Target},
			{name = "probe-layout-precedence", at = .Before_Handoff, leaf = .Extra, source_closes = 2, target_closes = 2, invalid_layout = true},
		}) {
			valid_log: string
			store, ready := wal_fixture(root, trial.name, clean = trial.clean, valid_log = &valid_log if trial.invalid_layout else nil)
			check(ready, trial.name)
			if !ready {
				continue
			}
			before := cache_files(store.root)
			if trial.invalid_layout {
				// The ordinary post-open refusal also has to release everything.
				probe: cache.Probe
				observed_store := store
				observed_store.probe = &probe
				result, err := cache.get(observed_store, "c", "s", {"a"}, NOW, touch = false)
				check(err == .Foreign_Database && result.arena == nil && result.results == nil, "invalid WAL layout refused")
				cache.destroy_result(&result)
				check_probe_releases(&probe, 2, 2, "invalid WAL layout")
				check(cache_files(store.root) == before && no_probe_left(store.root), "ordinary invalid WAL cleanup")
			}
			tamper := Probe_Tampering{root = store.root, trial = trial, live = before}
			// lifetime: the synchronous inspection borrows tamper until the public call returns.
			probe := cache.Probe{on_probe_step = tamper_probe, probe_step_data = &tamper, fail_close = trial.fail_close}
			faulty := store
			faulty.probe = &probe
			if trial.maintenance {
				report, err := cache.maintain(faulty, {"c"}, NOW, 60_000_000_000)
				check(err == .None && report.failed_cache_count == 1 && report.skipped_cache_count == 0 &&
				      len(report.failed_cache_ids) == 1 && report.failed_cache_ids[0] == "c", "maintenance classifies private collision as failed")
				cache.destroy_maintenance(&report)
			} else {
				result, err := cache.get(faulty, "c", "s", {"a"}, NOW, touch = false)
				want := cache.Error.Foreign_Database if trial.invalid_layout else .Io
				check(err == want && result.arena == nil && result.results == nil, fmt.tprintf("%s refused: %v", trial.name, err))
				cache.destroy_result(&result)
			}
			check_probe_releases(&probe, trial.source_closes, trial.target_closes, trial.name)
			check(cache_files(store.root) == before, fmt.tprintf("%s changed the live files", trial.name))
			setup := tamper.ran == 1 && tamper.done
			if trial.action == .Replace_Stage {
				setup = setup && tamper.pins == 1 && tamper.handoffs == 1
			}
			check(setup, fmt.tprintf("%s hook setup", trial.name))
			if !setup || !restore_probe_trial(&tamper) {
				continue
			}
			if trial.invalid_layout {
				check(plant(join(store.root, PROBE_TEST_NAMES[.Wal]), valid_log, 0o600), "restore valid WAL frames")
			}
			check_wal_readback(store, 1 if trial.clean else 2, trial.name)
		}
	}

	Admission_Counts :: [cache.Admission_Step]int

	count_admission_step :: proc(data: rawptr, at: cache.Admission_Step, _: string) {
		counts := (^Admission_Counts)(data)
		counts^[at] += 1
	}

	probe_wal_variants :: proc(root: string) {
		for zero_log in ([]bool{false, true}) {
			label := "probe-zero-wal" if zero_log else "probe-clean-wal"
			store, ready := wal_fixture(root, label, clean = true)
			check(ready, label)
			if !ready {
				continue
			}
			if zero_log {
				check(plant(join(store.root, PROBE_TEST_NAMES[.Wal]), "", 0o600), "zero-length WAL fixture")
			}
			check_wal_readback(store, 2 if zero_log else 1, label)
		}

		wal_store, ready := wal_fixture(root, "probe-stale-wal-source")
		check(ready, "stale WAL source")
		if !ready {
			return
		}
		store := cache.Store{root = join(root, "probe-delete-stale-wal")}
		created := posix.mkdir(cpath(store.root), transmute(posix.mode_t)u16(0o700)) == .OK
		check(created, "create DELETE fixture directory")
		if !created {
			return
		}
		_, seeded := store_rows(store, "c", "s", {entry("a", 9)})
		check(seeded == .None, "seed DELETE database")
		if seeded != .None {
			return
		}
		before, donor := cache_files(store.root), cache_files(wal_store.root)
		header := before[0].data
		delete_ready := before[0].presence == .Present && len(header) >= 100 && header[18] == 1 && header[19] == 1 &&
		                before[1].presence == .Absent && before[2].presence == .Absent && before[3].presence == .Absent
		donor_ready := donor[1].presence == .Present && len(donor[1].data) > 0
		check(delete_ready, "DELETE main has format bytes 1/1 and no sidecars")
		check(donor_ready, "donor has a nonempty WAL")
		if !delete_ready || !donor_ready {
			return
		}
		wal_path := join(store.root, PROBE_TEST_NAMES[.Wal])
		planted := plant(wal_path, donor[1].data, 0o600)
		check(planted, "plant donor WAL beside DELETE database")
		if !planted {
			return
		}
		paired := cache_files(store.root)
		wal := paired[1]
		expected := before
		expected[1] = wal
		different_file := wal.shape[0] != donor[1].shape[0] || wal.shape[1] != donor[1].shape[1]
		donor_unchanged := cache_files(wal_store.root) == donor
		pair_ready := private_test_file(wal) && different_file && wal.data == donor[1].data && paired == expected && donor_unchanged
		check(pair_ready, "only a distinct copy of the donor WAL was planted")
		if !pair_ready {
			return
		}

		for maintenance in ([]bool{false, true}) {
			label := "ambiguous WAL maintain" if maintenance else "ambiguous WAL get"
			probe: cache.Probe
			steps: Admission_Counts
			input := store
			// lifetime: the public call synchronously borrows probe and steps.
			input.probe, input.on_step, input.step_data = &probe, count_admission_step, &steps
			refused: bool
			if maintenance {
				report, err := cache.maintain(input, {"c"}, NOW, 60_000_000_000)
				refused = err == .None && report.status == "ok" && report.skipped_cache_count == 1 &&
				          report.cache_count == 0 && report.failed_cache_count == 0 && len(report.failed_cache_ids) == 0 &&
				          report.deferred_cache_count == 0 && report.entry_count == 0 && report.byte_count == 0 &&
				          report.protected_byte_count == 0 && report.expired_entry_count == 0 && report.evicted_entry_count == 0
				check(refused, "maintenance skips the ambiguous WAL without totals or failures")
				cache.destroy_maintenance(&report)
			} else {
				result, err := cache.get(input, "c", "s", {"a"}, NOW, touch = false)
				refused = err == .Foreign_Database && result.arena == nil && result.results == nil
				check(refused, fmt.tprintf("ambiguous WAL get refused: %v", err))
				cache.destroy_result(&result)
			}
			no_live_access := steps[.Inspected] == 0 && steps[.Writable_Open] == 0
			check(no_live_access, fmt.tprintf("%s reached live admission", label))
			released := check_probe_releases(&probe, 2, 2, label)
			pair_unchanged := cache_files(store.root) == paired
			donor_unchanged = cache_files(wal_store.root) == donor
			clean := no_probe_left(store.root) && no_probe_left(wal_store.root)
			check(pair_unchanged && donor_unchanged && clean, fmt.tprintf("%s changed files or left a probe", label))
			if !refused || !no_live_access || !released || !pair_unchanged || !donor_unchanged || !clean {
				return
			}
		}

		pair_unchanged := cache_files(store.root) == paired
		check(pair_unchanged, "the planted WAL still belongs to the fixture")
		if !pair_unchanged {
			return
		}
		removed := posix.unlink(cpath(wal_path)) == .OK
		check(removed, "remove the fixture's unchanged WAL")
		if !removed {
			return
		}
		restored := observed(wal_path, false).presence == .Absent && cache_files(store.root) == before
		donor_unchanged = cache_files(wal_store.root) == donor
		check(restored && donor_unchanged, "both fixtures match their original snapshots")
		if !restored || !donor_unchanged {
			return
		}
		check_wal_readback(store, 0, "restored DELETE", payload = `{"value":9}`)
		check_wal_readback(wal_store, 2, "independent committed donor")
	}
}

// Unchanged rows cost no scratch, and a late failure releases nothing.
bounded_reconcile :: proc(root: string) {
	bytes: [2]int
	for count, i in ([]int{400, 800}) {
		store := subdir(root, fmt.tprintf("reconcile-n%d", count))
		seed_many(store, "s", count)
		probe: cache.Probe
		observed := store
		observed.probe = &probe
		result, err := cache.reconcile(observed, "c", "s", `[]`, NOW)
		check(err == .None && len(result.results) == 0, "nothing to change")
		cache.destroy_result(&result)
		bytes[i] = probe.bytes
	}
	check(bounded_bytes(bytes[0], bytes[1], eviction_budget(len(root) + len("/reconcile-n800"), false)), "scratch follows the changes")

	store := subdir(root, "reconcile-late")
	_, seeded := store_rows(store, "c", "s", {entry("a", 1, true), entry("b", 1, true), entry("c", 1, true)})
	check(seeded == .None, "seed rows")
	before := durable(store, "c")
	probe := cache.Probe{fail_after_update = 2}
	faulty := store
	faulty.probe = &probe
	result, err := cache.reconcile(faulty, "c", "s", `[]`, NOW)
	check(probe.failed_after_update && probe.updated == 2 && err == .Io && result.arena == nil, "a late fault")
	cache.destroy_result(&result)
	check(durable(store, "c") == before, "no release was committed")

	probe = {fail_after_update = 2}
	result, err = cache.put(faulty, "c", "s", {entry("d")}, NOW, `[]`)
	check(probe.failed_after_update && err == .Io && result.arena == nil, "a late fault inside a put")
	cache.destroy_result(&result)
	check(durable(store, "c") == before, "neither releases nor the new row")

	result, err = cache.put(store, "c", "s", {entry("d")}, NOW, `[]`)
	check(err == .None && protected_count(store) == "0", "the healthy put releases all")
	cache.destroy_result(&result)
}

// The one-entry put with no references releases every protected row, a page at a
// time: twice the releases ask for no more scratch.
nested_releases :: proc(root: string) {
	bytes: [2]int
	for count, i in ([]int{400, 800}) {
		store := subdir(root, fmt.tprintf("nested-n%d", count))
		seed_many(store, "s", count, shielded = count)
		probe: cache.Probe
		observed := store
		observed.probe = &probe
		result, err := cache.put(observed, "c", "s", {entry("new")}, NOW, `[]`)
		check(err == .None && len(result.results) == 1 && result.results[0].status == "stored", "one stored reply")
		cache.destroy_result(&result)
		check(probe.updated == count && !probe.failed_after_update, "one update for each release")
		check(protected_count(store) == "0", "every row released")
		check(row_count(store) == fmt.tprintf("%d", count + 1), "the original rows and the new one")
		bytes[i] = probe.bytes
	}
	// Setup and one put, and one page: two builders a row of the page, each with
	// 64 bytes for names of at most 4.
	ceiling := eviction_budget(len(root) + len("/nested-n800"), false) + cache_page_bytes()
	check(bounded_bytes(bytes[0], bytes[1], ceiling), "scratch does not follow the releases")

	store := subdir(root, "nested-late")
	seed_many(store, "s", 200, shielded = 200)
	before := durable(store, "c")
	probe := cache.Probe{fail_after_update = 150}
	faulty := store
	faulty.probe = &probe
	result, err := cache.put(faulty, "c", "s", {entry("new")}, NOW, `[]`)
	check(probe.failed_after_update && probe.updated == 150 && err == .Io, "a fault on the third page")
	check(result.arena == nil && result.results == nil, "no output")
	cache.destroy_result(&result)
	check(durable(store, "c") == before, "no release, row or sequence was committed")
	// The conflicting reference names the last row in page order.
	stale := fmt.tprintf(`[{{"key":"k199","revision":"%s"}}]`, strings.repeat("0", 64, context.temp_allocator))
	probe = {}
	result, err = cache.put(faulty, "c", "s", {entry("new")}, NOW, stale)
	check(err == .Revision_Conflict && probe.updated == 0 && result.arena == nil, "a late conflict updates nothing")
	cache.destroy_result(&result)
	check(durable(store, "c") == before, "the conflict changed nothing")
	result, err = cache.put(store, "c", "s", {entry("new")}, NOW, `[]`)
	check(err == .None && protected_count(store) == "0", "the retry releases all")
	cache.destroy_result(&result)
}

// Rows of one scope under both spellings across several pages, one retained
// through another spelling of its key, and an unrelated scope between them.
nested_aliases :: proc(root: string) {
	store := subdir(root, "nested-aliases")
	kept, err := store_rows(store, "c", COMPOSED, {entry(COMPOSED, 1, true)})
	check(err == .None, "seed the retained row")
	_, other := store_rows(store, "c", "f", {entry("other", 1, true)})
	check(other == .None, "seed an unrelated scope")
	for scope, s in ([]string{COMPOSED, DECOMPOSED}) {
		rows := make([]cache.Put, 100, context.temp_allocator)
		for &row, i in rows {
			row = entry(fmt.tprintf("k%d-%03d", s, i), 1, i % 3 != 0)
		}
		_, seeded := store_rows(store, "c", scope, rows)
		check(seeded == .None, "seed both spellings")
	}
	probe: cache.Probe
	observed := store
	observed.probe = &probe
	references := fmt.tprintf(`[{{"key":"%s","revision":"%s"}},{{"key":"k1-000","revision":"%s"}}]`, DECOMPOSED, kept, revision_of(store, DECOMPOSED, "k1-000"))
	result, put_err := cache.put(observed, "c", COMPOSED, {entry("new")}, NOW, references)
	check(put_err == .None && len(result.results) == 1, "a put over both spellings")
	cache.destroy_result(&result)
	// 66 protected rows a spelling are released, and k1-000 gains protection.
	check(probe.updated == 133, "only the changed rows are written")
	check(protected_count(store) == "3", "two retained rows and the unrelated one")
}
