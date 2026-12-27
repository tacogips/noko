package webcollect

import "core:bytes"
import "core:crypto/sha2"

SNAPSHOT_LIMIT :: 16384

@(private)
POLICY :: "web-index-v1 https:443 same-origin main-v1 alias:index.html pages:4 depth:2 queue:2 links:16 records:12 redirect:1 retry:1 requests:16 tcp:4 encoded:65536 decoded:65536/196608 hop-ms:2000 invocation-ms:40000 host-ms:45000 state:16384"

@(private)
Binding :: struct {
	home, key: string,
	home_dev, home_ino, dir_dev, dir_ino, uid: u64,
}

@(private)
Codec :: struct {
	data: []u8,
	offset: int,
	bad: bool,
}

@(private)
take :: proc(b: ^Codec, size: int) -> []u8 {
	if b.bad || size < 0 || size > len(b.data) - b.offset {
		b.bad = true
		return nil
	}
	block := b.data[b.offset:b.offset+size]
	b.offset += size
	return block
}

@(private)
write_int :: proc(b: ^Codec, value: u64, size: int) {
	for &byte, i in take(b, size) {byte = u8(value >> uint(8 * i))}
}

@(private)
read_int :: proc(b: ^Codec, size: int) -> (value: u64) {
	for byte, i in take(b, size) {value |= u64(byte) << uint(8 * i)}
	return
}

@(private)
write_text :: proc(b: ^Codec, value: string) {
	write_int(b, u64(len(value)), 2)
	copy(take(b, len(value)), value)
}

@(private)
read_text :: proc(b: ^Codec) -> string {
	return string(take(b, int(read_int(b, 2))))
}

@(private)
digest :: proc(data: []u8) -> (sum: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)string("noko-web-collection-snapshot-v1"))
	sha2.update(&h, data)
	sha2.final(&h, sum[:])
	return
}

@(private)
encode :: proc(data: []u8, owner: Binding, source: Source, s: ^State) -> []u8 {
	b := Codec{data = data}
	write_text(&b, POLICY)
	write_text(&b, source.url)
	write_text(&b, owner.home)
	write_text(&b, owner.key)
	for value in ([]u64{owner.uid, owner.home_dev, owner.home_ino, owner.dir_dev, owner.dir_ino}) {
		write_int(&b, value, 8)
	}
	for value in ([]u8{u8(s.phase), s.revision, s.pages, s.scheduled, s.count, s.requests, u8(s.target)}) {
		write_int(&b, u64(value), 1)
	}
	write_int(&b, u64(s.decoded), 4)
	write_int(&b, u64(s.charged), 4)
	for &key in s.page_keys[:s.scheduled] {
		write_text(&b, url_text(&key.url))
		write_int(&b, u64(key.depth), 1)
	}
	for &item in s.items[:s.count] {write_text(&b, url_text(&item))}
	for &page in s.history[:s.pages] {
		write_int(&b, u64(page.decoded), 4)
		write_int(&b, u64(page.count), 1)
		for ref in page.links[:page.count] {
			write_int(&b, u64(ref.kind), 1)
			write_int(&b, u64(ref.index), 1)
		}
	}
	for entry in s.ledger[:s.requests] {
		for value in ([]u8{entry.ticket, entry.page, u8(entry.target), entry.attempt, u8(entry.result)}) {
			write_int(&b, u64(value), 1)
		}
		write_int(&b, u64(entry.credit), 4)
	}
	hash_at := b.offset
	hash := take(&b, 32)
	if b.bad {return nil}
	sum := digest(data[:hash_at])
	copy(hash, sum[:])
	return data[:b.offset]
}

@(private)
decode :: proc(data: []u8, owner: Binding, source: Source, s: ^State) -> Decision {
	if len(data) < 32 || len(data) > SNAPSHOT_LIMIT {return .Corrupt}
	payload := data[:len(data)-32]
	sum := digest(payload)
	if !bytes.equal(sum[:], data[len(payload):]) {return .Corrupt}
	b := Codec{data = payload}
	if read_text(&b) != POLICY || read_text(&b) != source.url ||
	   read_text(&b) != owner.home || read_text(&b) != owner.key {return .Conflict}
	for value in ([]u64{owner.uid, owner.home_dev, owner.home_ino, owner.dir_dev, owner.dir_ino}) {
		if read_int(&b, 8) != value {return .Conflict}
	}
	s^ = {}
	s.phase = Phase(read_int(&b, 1))
	s.revision = u8(read_int(&b, 1))
	s.pages = u8(read_int(&b, 1))
	s.scheduled = u8(read_int(&b, 1))
	s.count = u8(read_int(&b, 1))
	s.requests = u8(read_int(&b, 1))
	s.target = Target(read_int(&b, 1))
	s.decoded = u32(read_int(&b, 4))
	s.charged = u32(read_int(&b, 4))
	if s.pages > s.scheduled || s.scheduled > PAGE_LIMIT || s.count > ITEM_LIMIT || s.requests > REQUEST_LIMIT {
		return .Corrupt
	}
	for &key in s.page_keys[:s.scheduled] {
		text := read_text(&b)
		url, ok := link_url(source, text, .Next)
		if !ok || url_text(&url) != text {return .Corrupt}
		key = {url, u8(read_int(&b, 1))}
	}
	for &item in s.items[:s.count] {
		text := read_text(&b)
		url, ok := link_url(source, text, .Bookmark)
		if !ok || url_text(&url) != text {return .Corrupt}
		item = url
	}
	for &page in s.history[:s.pages] {
		page.decoded = u32(read_int(&b, 4))
		page.count = u8(read_int(&b, 1))
		if page.count > LINK_SLOTS {return .Corrupt}
		for &ref in page.links[:page.count] {
			ref.kind = Link_Kind(read_int(&b, 1))
			ref.index = u8(read_int(&b, 1))
			switch ref.kind {
			case .Bookmark: if ref.index >= s.count {return .Corrupt}
			case .Next: if ref.index >= s.scheduled {return .Corrupt}
			case .Invalid: return .Corrupt
			}
			if ref.kind != .Bookmark && ref.kind != .Next {return .Corrupt}
		}
	}
	for &entry in s.ledger[:s.requests] {
		entry = {u8(read_int(&b, 1)), u8(read_int(&b, 1)), Target(read_int(&b, 1)),
		         u8(read_int(&b, 1)), Disposition(read_int(&b, 1)), u32(read_int(&b, 4))}
	}
	if b.bad || b.offset != len(payload) {return .Corrupt}
	return .Ok
}

// Re-derive the frontier, records and charges from bounded page and request
// history. Equality also rejects impossible phase, revision and ledger fields.
@(private)
validate :: proc(stored, replay, next: ^State, page: ^Page, source: Source) -> bool {
	init(replay, source)
	for want in stored.ledger[:stored.requests] {
		if reserve_next(replay) != .Ok {return false}
		ticket := replay.revision
		switch want.result {
		case .Pending:
		case .Commit:
			if replay.pages >= stored.pages {return false}
			history := &stored.history[replay.pages]
			page.count, page.decoded = history.count, history.decoded
			for ref, i in history.links[:history.count] {
				switch ref.kind {
				case .Bookmark: page.links[i] = {ref.kind, stored.items[ref.index]}
				case .Next: page.links[i] = {ref.kind, stored.page_keys[ref.index].url}
				case .Invalid: return false
				}
			}
			if commit(replay, next, ticket, page) != .Ok {return false}
			replay^ = next^
		case .Stopped:
			stop(replay)
		case .Lost, .Redirect, .Retry, .Failed, .Refused_Response:
			if settle(replay, ticket, want.result) != .Ok {return false}
		}
	}
	if stored.phase == .Failed || (stored.phase == .Stopped && replay.revision + 2 == stored.revision) {
		if replay.phase == .Ready && fail_exhausted(replay) != .Ok {return false}
	}
	if stored.phase == .Stopped {stop(replay)}
	return replay^ == stored^
}
