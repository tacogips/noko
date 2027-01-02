package webcollect

import "core:bytes"
import "core:crypto/sha2"
import "core:strings"

STRATEGY_LIMIT :: 8192
STRATEGY_SOURCE_LIMIT :: 4096
STRATEGY_ITEMS :: 50

Rule_Kind :: enum u8 { Invalid, Feed, Json_Field, Visible_Links, Model }

Strategy :: struct {
	key, source, field: string,
	kind: Rule_Kind,
	revision: u64,
	count: int,
}

// Caller owns this buffer. Strings returned by strategy_read borrow it until
// the caller overwrites it.
Strategy_Read :: struct {
	data: [STRATEGY_LIMIT + 1]u8,
	home_dev, home_ino, dir_dev, dir_ino, file_dev, file_ino: u64,
	revision: u64,
	record_stamp: [4]i64,
	record_checksum: [32]u8,
	checked, present: bool,
}

valid_field :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 32 {return false}
	for c, i in transmute([]u8)s {
		switch c {
		case 'a'..='z', 'A'..='Z', '_':
		case '0'..='9': if i == 0 {return false}
		case: return false
		}
	}
	return true
}

@(private)
valid_strategy :: proc(s: Strategy) -> bool {
	if !valid_key(s.key) || !strings.has_prefix(s.source, "https://") ||
	   strings.index_any(s.source, "?#") >= 0 || len(s.source) > STRATEGY_SOURCE_LIMIT ||
	   s.revision == 0 || s.count < 1 || s.count > STRATEGY_ITEMS {return false}
	switch s.kind {
	case .Json_Field: return valid_field(s.field)
	case .Feed, .Visible_Links, .Model: return s.field == ""
	case .Invalid: return false
	}
	return false
}

@(private)
strategy_checksum :: proc(data: []u8) -> (sum: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)string("noko-web-strategy-v1"))
	sha2.update(&h, data)
	sha2.final(&h, sum[:])
	return
}

@(private)
strategy_encode :: proc(dst: []u8, owner: ^Strategy_Read, rule: Strategy) -> []u8 {
	if !valid_strategy(rule) {return nil}
	b := Codec{data = dst}
	write_int(&b, 1, 1)
	for value in ([]u64{owner.home_dev, owner.home_ino, owner.dir_dev, owner.dir_ino, rule.revision}) {
		write_int(&b, value, 8)
	}
	write_text(&b, rule.key)
	write_text(&b, rule.source)
	write_text(&b, rule.field)
	write_int(&b, u64(rule.kind), 1)
	write_int(&b, u64(rule.count), 1)
	end := b.offset
	hash := take(&b, 32)
	if b.bad {return nil}
	sum := strategy_checksum(dst[:end])
	copy(hash, sum[:])
	return dst[:b.offset]
}

@(private)
strategy_decode :: proc(data: []u8, owner: ^Strategy_Read, key: string) -> (Strategy, Decision) {
	if len(data) < 32 || len(data) > STRATEGY_LIMIT {return {}, .Corrupt}
	payload := data[:len(data)-32]
	sum := strategy_checksum(payload)
	if !bytes.equal(sum[:], data[len(payload):]) {return {}, .Corrupt}
	b := Codec{data = payload}
	if read_int(&b, 1) != 1 {return {}, .Corrupt}
	for value in ([]u64{owner.home_dev, owner.home_ino, owner.dir_dev, owner.dir_ino}) {
		if read_int(&b, 8) != value {return {}, .Corrupt}
	}
	rule: Strategy
	rule.revision = read_int(&b, 8)
	rule.key = read_text(&b)
	rule.source = read_text(&b)
	rule.field = read_text(&b)
	rule.kind = Rule_Kind(read_int(&b, 1))
	rule.count = int(read_int(&b, 1))
	if b.bad || b.offset != len(payload) || rule.key != key || !valid_strategy(rule) {return {}, .Corrupt}
	return rule, .Ok
}
