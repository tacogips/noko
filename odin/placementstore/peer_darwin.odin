package placementstore

import placement "../placement"

Lease_Peer_Phase :: enum u8 {None, Ready, Consumed, Result, Stopped}

Lease_Peer_Attempt :: struct {
	tuple: placement.Lease_Tuple,
	phase: Lease_Peer_Phase,
	name: [MAX_NAME]u8,
	result: Lease_Receipt,
	code: u16,
	digest: placement.Digest,
	disposed, acknowledged: bool,
	device, inode: i64, // identity of the original lifetime lock
}

Lease_Peer_Store :: struct {
	identity: Lease_Identity,
	realm, boot, instance: placement.Lease_Id,
	id: placement.Lease_Peer_Id,
	epoch, high_water: u32,
	now: u64,
	stopped: bool,
	attempts: [placement.MAX_ATTEMPTS]Lease_Peer_Attempt,
	revision: i64,
}

lease_init_peer :: proc(s: ^Lease_Store, p: ^Lease_Peer_Store) -> Error {
	if !s.transaction || !s.write || !lease_peer_valid(p) || p.revision != 0 ||
	   p.epoch != 0 || p.high_water != 0 {return .Invalid}
	db := s.handle.db
	ddl := [?]cstring{
		"CREATE TABLE peer(id INTEGER PRIMARY KEY CHECK(id=1),version INTEGER NOT NULL,fingerprint BLOB NOT NULL CHECK(length(fingerprint)=32),device INTEGER NOT NULL,inode INTEGER NOT NULL,realm BLOB NOT NULL CHECK(length(realm)=16),boot BLOB NOT NULL CHECK(length(boot)=16),instance BLOB NOT NULL CHECK(length(instance)=16),peer_id BLOB NOT NULL CHECK(length(peer_id)=32),epoch INTEGER NOT NULL CHECK(epoch>=0),high_water INTEGER NOT NULL CHECK(high_water BETWEEN 0 AND 2),clock INTEGER NOT NULL CHECK(clock>=0),stopped INTEGER NOT NULL CHECK(stopped IN (0,1)),revision INTEGER NOT NULL CHECK(revision>=0)) STRICT",
		"CREATE TABLE custody(generation INTEGER PRIMARY KEY CHECK(generation BETWEEN 1 AND 2),binding BLOB NOT NULL UNIQUE CHECK(length(binding)=252),phase INTEGER NOT NULL CHECK(phase BETWEEN 1 AND 4),name BLOB NOT NULL CHECK(length(name)<=64),device INTEGER NOT NULL,inode INTEGER NOT NULL) STRICT",
		"CREATE TABLE result_outbox(generation INTEGER PRIMARY KEY REFERENCES custody(generation),code INTEGER NOT NULL CHECK(code BETWEEN 0 AND 65535),digest BLOB NOT NULL CHECK(length(digest)=32),bytes BLOB NOT NULL CHECK(length(bytes) BETWEEN 1 AND 1024),disposed INTEGER NOT NULL CHECK(disposed IN (0,1)),acknowledged INTEGER NOT NULL CHECK(acknowledged BETWEEN 0 AND disposed)) STRICT",
	}
	for sql in ddl {
		if e := lease_run(db, sql); e != .None {return e}
	}
	return lease_write(db, "INSERT INTO peer VALUES(1,?,?,?,?,?,?,?,?,0,0,?,0,0)",
		i64(LEASE_SCHEMA_VERSION), p.identity.fingerprint[:], p.identity.device, p.identity.inode,
		p.realm[:], p.boot[:], p.instance[:], p.id[:], i64(p.now))
}

lease_load_peer :: proc(s: ^Lease_Store, out: ^Lease_Peer_Store) -> Error {
	if !s.transaction {return .Invalid}
	db := s.handle.db
	if err := lease_version(db, true); err != .None {return err}
	row, err := lease_row(db, "SELECT fingerprint,device,inode,realm,boot,instance,peer_id,epoch,high_water,clock,stopped,revision FROM peer WHERE id=1")
	if err != .None {return err}
	p: Lease_Peer_Store
	_ = lease_bytes(&row, p.identity.fingerprint[:])
	p.identity.device = lease_integer(&row, max(i64))
	p.identity.inode = lease_integer(&row, max(i64))
	_ = lease_bytes(&row, p.realm[:])
	_ = lease_bytes(&row, p.boot[:])
	_ = lease_bytes(&row, p.instance[:])
	_ = lease_bytes(&row, p.id[:])
	p.epoch = u32(lease_integer(&row, i64(max(u32))))
	p.high_water = u32(lease_integer(&row, placement.MAX_ATTEMPTS))
	p.now = u64(lease_integer(&row, max(i64)))
	p.stopped = lease_integer(&row, 1) == 1
	p.revision = lease_integer(&row, max(i64))
	if e := lease_row_end(&row); e != .None {return e}

	count, count_err := scalar(db, "SELECT count(*) FROM custody")
	if count_err != .None {return count_err}
	if count < 0 || count > placement.MAX_ATTEMPTS {return .Corrupt}
	if count != 0 {
		row, err = lease_row(db, "SELECT generation,binding,phase,name,device,inode FROM custody ORDER BY generation")
		if err != .None {return err}
		for index in 0 ..< int(count) {
			if index > 0 {
				if sqlite3_step(row.stmt) != SQLITE_ROW {
					_ = sqlite3_finalize(row.stmt)
					return .Corrupt
				}
				row.col = 0
			}
			gen := lease_integer(&row, placement.MAX_ATTEMPTS)
			if gen < 1 {
				_ = sqlite3_finalize(row.stmt)
				return .Corrupt
			}
			a := &p.attempts[gen - 1]
			encoded: [placement.LEASE_TUPLE_BYTES]u8
			_ = lease_bytes(&row, encoded[:])
			ok: bool
			a.tuple, ok = placement.lease_decode_tuple(encoded[:])
			row.valid = row.valid && ok
			a.phase = Lease_Peer_Phase(lease_integer(&row, i64(Lease_Peer_Phase.Stopped)))
			name_len := lease_bytes(&row, a.name[:], false)
			if !(name_len == int(a.tuple.input.name_len) || (name_len == 0 && a.phase == .Stopped && a.name == {})) {
				row.valid = false
			}
			a.device = lease_integer(&row, max(i64))
			a.inode = lease_integer(&row, max(i64))
		}
		if e := lease_row_end(&row); e != .None {return e}
	}
	results, rerr := scalar(db, "SELECT count(*) FROM result_outbox")
	if rerr != .None {return rerr}
	if results < 0 || results > count {return .Corrupt}
	if results != 0 {
		row, err = lease_row(db, "SELECT generation,code,digest,bytes,disposed,acknowledged FROM result_outbox ORDER BY generation")
		if err != .None {return err}
		for index in 0 ..< int(results) {
			if index > 0 {
				if sqlite3_step(row.stmt) != SQLITE_ROW {
					_ = sqlite3_finalize(row.stmt)
					return .Corrupt
				}
				row.col = 0
			}
			gen := lease_integer(&row, placement.MAX_ATTEMPTS)
			if gen < 1 || p.attempts[gen - 1].phase == .None {
				_ = sqlite3_finalize(row.stmt)
				return .Corrupt
			}
			a := &p.attempts[gen - 1]
			a.code = u16(lease_integer(&row, i64(max(u16))))
			_ = lease_bytes(&row, a.digest[:])
			a.result.length = u16(lease_bytes(&row, a.result.bytes[:], false))
			a.disposed = lease_integer(&row, 1) == 1
			a.acknowledged = lease_integer(&row, 1) == 1
		}
		if e := lease_row_end(&row); e != .None {return e}
	}
	if !lease_peer_valid(&p) {return .Corrupt}
	out^ = p
	return .None
}

@(private)
lease_peer_valid :: proc(p: ^Lease_Peer_Store) -> bool {
	if p.identity.inode <= 0 || p.identity.fingerprint == {} || p.realm == {} ||
	   p.boot == {} || p.instance == {} || !placement.lease_peer_id_valid(p.id) ||
	   p.high_water > placement.MAX_ATTEMPTS || p.now > u64(max(i64)) {return false}
	high: u32
	for &a, index in p.attempts {
		if a.phase == .None {
			if a != {} {return false}
			continue
		}
		t := &a.tuple
		if t.binding.gen != u32(index + 1) || t.binding.epoch > p.epoch ||
		   t.realm != p.realm || t.peer != p.id || t.instance != p.instance ||
		   (a.phase != .Stopped && (p.stopped || t.binding.gen != p.high_water)) {return false}
		if a.phase != .Stopped && a.inode <= 0 {return false}
		if a.acknowledged && !a.disposed {return false}
		if a.result.length != 0 {
			if (a.phase != .Result && a.phase != .Stopped) || a.inode <= 0 || a.result.length > MAX_RESULT ||
			   sha256(a.result.bytes[:a.result.length]) != a.digest {return false}
		} else if a.phase == .Result || a.disposed || a.code != 0 || a.digest != {} {return false}
		high = u32(index + 1)
	}
	return high == p.high_water
}

lease_save_peer :: proc(s: ^Lease_Store, p: ^Lease_Peer_Store, expected: i64) -> Error {
	if !s.transaction || !s.write || !lease_peer_valid(p) || expected < 0 || expected == max(i64) {return .Invalid}
	db := s.handle.db
	revision, err := scalar(db, "SELECT revision FROM peer WHERE id=1")
	if err != .None {return err}
	if revision != expected || p.revision != expected {return .Stale}
	err = lease_write(db, "UPDATE peer SET epoch=?,high_water=?,clock=?,stopped=?,revision=? WHERE id=1 AND epoch<=? AND high_water<=? AND clock<=?",
		i64(p.epoch), i64(p.high_water), i64(p.now), i64(p.stopped), revision + 1,
		i64(p.epoch), i64(p.high_water), i64(p.now))
	if err != .None {return err}
	changed, cerr := scalar(db, "SELECT changes()")
	if cerr != .None {return cerr}
	if changed != 1 {return .Invalid}
	for &a, idx in p.attempts {
		if a.phase == .None {continue}
		binding := placement.lease_encode_tuple(&a.tuple)
		generation := i64(idx + 1)
		name_len := a.tuple.input.name_len if a.name != {} else 0
		err = lease_write(db, "INSERT INTO custody VALUES(?,?,?,?,?,?) ON CONFLICT(generation) DO UPDATE SET phase=excluded.phase WHERE binding=excluded.binding AND name=excluded.name AND device=excluded.device AND inode=excluded.inode AND phase<=excluded.phase",
			generation, binding[:], i64(a.phase), a.name[:name_len], a.device, a.inode)
		if err != .None {return err}
		changed, cerr = scalar(db, "SELECT changes()")
		if cerr != .None {return cerr}
		if changed != 1 {return .Corrupt}
		if a.result.length != 0 {
			err = lease_write(db, "INSERT INTO result_outbox VALUES(?,?,?,?,?,?) ON CONFLICT(generation) DO UPDATE SET disposed=excluded.disposed,acknowledged=excluded.acknowledged WHERE code=excluded.code AND digest=excluded.digest AND bytes=excluded.bytes AND (disposed=0 OR (disposed=excluded.disposed AND acknowledged=excluded.acknowledged))",
				generation, i64(a.code), a.digest[:], a.result.bytes[:a.result.length], i64(a.disposed), i64(a.acknowledged))
			if err != .None {return err}
			changed, cerr = scalar(db, "SELECT changes()")
			if cerr != .None {return cerr}
			if changed != 1 {return .Corrupt}
		}
	}
	return .None
}
