package connector_host

// Canonical store snapshot. One file of at most 64 KiB: fixed header, ROUTES slots in
// route order, SHA-256 of everything before it. Little endian fixed width integers.
// Decoding is strict: exact format version, exact length, no trailing bytes, zero pads,
// consistent slot states and only linked revisions with their linked pins.

import catalog "../catalog"

STORE_MAGIC :: "NKCH"
STORE_VERSION :: u32(1)
MAX_STORE_BYTES :: 64 * 1024
HEADER_BYTES :: 4 + 4 + 4 + 4 + 8 + 8 + 16 + 8 + 4
GRANT_BYTES :: 4 + 32 + 8 + 8 + 8 + 32 + 8 + 8
SLOT_BYTES :: 1 + 1 + 2 + 8 + 4 + 4 + 32 + GRANT_BYTES
IMAGE_BYTES :: HEADER_BYTES + ROUTES * SLOT_BYTES + DIGEST_BYTES

Header :: struct {
	owner:       u32,
	device:      u64,
	inode:       u64,
	incarnation: [16]u8,
	watermark:   u64, // highest trusted time observed by a change
}

Image :: struct {
	header: Header,
	slots:  [ROUTES]Slot,
}

// Public identity of a store. Grants and requests bind to it.
store_id :: proc(h: Header) -> Digest {
	hs: Hasher
	hasher_init(&hs)
	h := h
	h_text(&hs, "noko.connector.store/1")
	h_u32(&hs, h.owner)
	h_u64(&hs, h.device)
	h_u64(&hs, h.inode)
	inc := h.incarnation
	h_bytes(&hs, inc[:])
	return h_final(&hs)
}

Writer :: struct {
	buf: []u8,
	n:   int,
}

@(private)
w_u8 :: proc(w: ^Writer, v: u8) {
	w.buf[w.n] = v
	w.n += 1
}

@(private)
w_le :: proc(w: ^Writer, v: u64, bytes: int) {
	for i in 0 ..< bytes {w_u8(w, u8((v >> uint(8 * i)) & 255))}
}

@(private)
w_raw :: proc(w: ^Writer, b: []u8) {
	copy(w.buf[w.n:], b)
	w.n += len(b)
}

@(private)
w_grant :: proc(w: ^Writer, g: Grant) {
	g := g
	w_le(w, u64(g.owner), 4)
	store := g.store
	w_raw(w, store[:])
	w_le(w, g.issued, 8)
	w_le(w, g.expiry, 8)
	w_le(w, g.generation, 8)
	target := g.target
	w_raw(w, target[:])
	w_le(w, g.input_cap, 8)
	w_le(w, g.output_cap, 8)
}

// Encode into out, which must hold IMAGE_BYTES. Returns the length.
encode :: proc(img: Image, out: []u8) -> int {
	if len(out) < IMAGE_BYTES {return 0}
	img := img
	w := Writer{buf = out}
	magic := STORE_MAGIC
	w_raw(&w, transmute([]u8)magic)
	w_le(&w, u64(STORE_VERSION), 4)
	w_le(&w, IMAGE_BYTES, 4)
	w_le(&w, u64(img.header.owner), 4)
	w_le(&w, img.header.device, 8)
	w_le(&w, img.header.inode, 8)
	incarnation := img.header.incarnation
	w_raw(&w, incarnation[:])
	w_le(&w, img.header.watermark, 8)
	w_le(&w, ROUTES, 4)
	for s_ in img.slots {
		s := s_
		w_u8(&w, s.route)
		w_u8(&w, u8(s.state))
		w_le(&w, 0, 2)
		w_le(&w, s.generation, 8)
		w_le(&w, u64(s.release), 4)
		w_le(&w, u64(s.floor), 4)
		pin := s.pin
		w_raw(&w, pin[:])
		w_grant(&w, s.grant)
	}
	sum := sha256(out[:w.n])
	w_raw(&w, sum[:])
	return w.n
}

Reader :: struct {
	buf: []u8,
	n:   int,
}

@(private)
r_le :: proc(r: ^Reader, bytes: int) -> u64 {
	v := u64(0)
	for i in 0 ..< bytes {v |= u64(r.buf[r.n + i]) << uint(8 * i)}
	r.n += bytes
	return v
}

@(private)
r_digest :: proc(r: ^Reader) -> Digest {
	d: Digest
	copy(d[:], r.buf[r.n:r.n + DIGEST_BYTES])
	r.n += DIGEST_BYTES
	return d
}

@(private)
r_grant :: proc(r: ^Reader) -> Grant {
	g: Grant
	g.owner = u32(r_le(r, 4))
	g.store = r_digest(r)
	g.issued = r_le(r, 8)
	g.expiry = r_le(r, 8)
	g.generation = r_le(r, 8)
	g.target = r_digest(r)
	g.input_cap = r_le(r, 8)
	g.output_cap = r_le(r, 8)
	return g
}

route_id :: proc(route: int) -> string {
	switch route {
	case 0: return catalog.ID_DETECT
	case 1: return catalog.ID_CONVERT
	case 2: return catalog.ID_PDF_INFO
	}
	return ""
}

route_of_id :: proc(id: string) -> (int, bool) {
	for i in 0 ..< ROUTES {
		if route_id(i) == id {return i, true}
	}
	return 0, false
}

// Linked ceilings of one route and release.
ceilings_of :: proc(route: int, release: u32) -> (Ceilings, bool) {
	r, ok := catalog.registration_lookup(route_id(route), release)
	if !ok {return {}, false}
	return Ceilings{input = r.input_ceiling, output = r.output_ceiling}, true
}

// Strict decode. Any deviation is Corrupt.
decode :: proc(data: []u8) -> (img: Image, why: Reason) {
	if len(data) != IMAGE_BYTES {return {}, .Corrupt}
	sum := sha256(data[:IMAGE_BYTES - DIGEST_BYTES])
	for i in 0 ..< DIGEST_BYTES {
		if data[IMAGE_BYTES - DIGEST_BYTES + i] != sum[i] {return {}, .Corrupt}
	}
	r := Reader{buf = data}
	if string(data[:4]) != STORE_MAGIC {return {}, .Corrupt}
	r.n = 4
	if u32(r_le(&r, 4)) != STORE_VERSION {return {}, .Corrupt}
	if r_le(&r, 4) != IMAGE_BYTES {return {}, .Corrupt}
	img.header.owner = u32(r_le(&r, 4))
	img.header.device = r_le(&r, 8)
	img.header.inode = r_le(&r, 8)
	copy(img.header.incarnation[:], data[r.n:r.n + 16])
	r.n += 16
	img.header.watermark = r_le(&r, 8)
	if r_le(&r, 4) != ROUTES {return {}, .Corrupt}
	id := store_id(img.header)
	for i in 0 ..< ROUTES {
		s: Slot
		s.route = u8(r_le(&r, 1))
		st := u8(r_le(&r, 1))
		if r_le(&r, 2) != 0 || st > u8(Slot_State.Revoked) || int(s.route) != i {return {}, .Corrupt}
		s.state = Slot_State(st)
		s.generation = r_le(&r, 8)
		s.release = u32(r_le(&r, 4))
		s.floor = u32(r_le(&r, 4))
		s.pin = r_digest(&r)
		s.grant = r_grant(&r)
		if !slot_consistent(s, img.header.owner, id) {return {}, .Corrupt}
		img.slots[i] = s
	}
	return img, .None
}

// A slot is consistent when its state, release, pin, floor and grant agree and every
// release is linked and its pin is current or listed as superseded for that release.
slot_consistent :: proc(s: Slot, owner: u32, store: Digest) -> bool {
	switch s.state {
	case .Absent:
		return s.release == 0 && s.pin == Digest{} && s.grant == Grant{}
	case .Inactive, .Revoked, .Active:
		if s.release == 0 || s.floor < s.release || s.generation == 0 {return false}
		id := route_id(int(s.route))
		c, cok := computed_pin(id, s.release)
		if !cok {return false}
		if c != s.pin && MUTANT != "any_stored_pin" {
			if MUTANT == "old_pin_unread" || !superseded_pin(id, s.release, s.pin) {return false}
		}
		if s.state != .Active {return s.grant == Grant{}}
		g := s.grant
		ce, ok := ceilings_of(int(s.route), s.release)
		return ok && g.owner == owner && g.store == store && g.generation == s.generation &&
			g.issued < g.expiry && g.input_cap > 0 && g.output_cap > 0 && g.input_cap <= ce.input && g.output_cap <= ce.output
	}
	return false
}

fresh_image :: proc(h: Header) -> Image {
	img := Image{header = h}
	for i in 0 ..< ROUTES {img.slots[i].route = u8(i)}
	return img
}
