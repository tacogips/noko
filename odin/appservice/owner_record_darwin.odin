#+build darwin
package appservice

import "core:time"

@(private)
OPEN_LIMIT :: 5 * time.Second
@(private)
Rendezvous :: struct {
	stamp: Desktop_Stamp,
	incarnation, challenge, nonce: [32]u8,
	expiry: i64,
	lock, profiles: Desktop_Pin,
	materialized: bool,
}

@(private)
RECORD_SIZE :: 250

@(private)
record_version :: proc(kind: u8) -> [8]u8 {
	return {'N', 'O', 'K', 'O', 'A', 'P', 1, kind}
}

@(private)
put_number :: proc(dst: []u8, n: u64) {
	for i in 0 ..< 8 {dst[i] = u8(n >> uint(i * 8))}
}

@(private)
get_number :: proc(src: []u8) -> u64 {
	n: u64
	for i in 0 ..< 8 {n |= u64(src[i]) << uint(i * 8)}
	return n
}

@(private)
record_encode :: proc(r: Rendezvous, kind: u8, out: ^[RECORD_SIZE]u8) {
	r := r
	version := record_version(kind)
	copy(out[:8], version[:])
	copy(out[8:40], r.incarnation[:])
	copy(out[40:72], r.stamp.owner[:])
	copy(out[72:104], r.challenge[:])
	copy(out[104:136], r.nonce[:])
	put_number(out[136:144], r.stamp.root.device)
	put_number(out[144:152], r.stamp.root.inode)
	put_number(out[152:160], u64(r.stamp.catalog_revision))
	put_number(out[160:168], r.stamp.member_generation)
	put_number(out[168:176], r.stamp.selection_generation)
	put_number(out[176:184], u64(r.expiry))
	out[184] = r.stamp.profile_n
	copy(out[185:217], r.stamp.profile[:])
	put_number(out[217:225], r.lock.device)
	put_number(out[225:233], r.lock.inode)
	put_number(out[233:241], r.profiles.device)
	put_number(out[241:249], r.profiles.inode)
	out[249] = 1 if r.materialized else 0
}

@(private)
record_decode :: proc(image: ^[RECORD_SIZE]u8, kind: u8) -> (r: Rendezvous, ok: bool) {
	version := record_version(kind)
	if string(image[:8]) != string(version[:]) {return {}, false}

	copy(r.incarnation[:], image[8:40])
	copy(r.stamp.owner[:], image[40:72])
	copy(r.challenge[:], image[72:104])
	copy(r.nonce[:], image[104:136])
	r.stamp.root = {get_number(image[136:144]), get_number(image[144:152])}
	r.stamp.catalog_revision = i64(get_number(image[152:160]))
	r.stamp.member_generation = get_number(image[160:168])
	r.stamp.selection_generation = get_number(image[168:176])
	r.expiry = i64(get_number(image[176:184]))
	r.stamp.profile_n = image[184]
	copy(r.stamp.profile[:], image[185:217])
	if image[249] > 1 {return {}, false}
	r.materialized = image[249] == 1
	r.lock = {get_number(image[217:225]), get_number(image[225:233])}
	r.profiles = {get_number(image[233:241]), get_number(image[241:249])}
	if r.lock.inode == 0 || !desktop_stamp_valid(r.stamp) || r.incarnation == {} || r.challenge == {} {return {}, false}
	if kind == 1 {return r, r.nonce == {} && r.expiry == 0}
	return r, r.nonce != {} && r.expiry > 0
}

@(private)
open_live :: proc(expiry: i64) -> bool {
	now := time.tick_now()._nsec
	return now >= 0 && expiry > now && u64(expiry) - u64(now) <= u64(OPEN_LIMIT)
}
