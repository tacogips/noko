package pdfwrite

// Encrypted input: authentication and decryption. Standard handler only:
// V2/R3 (RC4), V4/R4 (V2, AESV2 and Identity crypt filters) and V5/R6
// (AESV3). Both user and owner passwords open a file.

import "core:crypto"

@(private)
Cipher :: enum u8 {
	Identity,
	Rc4,
	Aes128,
	Aes256,
}

@(private)
Cipher_State :: struct {
	active:   bool,
	stm, str: Cipher,
	key:      [32]u8,
	key_len:  int,
	metadata: bool, // false: /Type /Metadata streams are stored plain
}

@(private)
cipher_wipe :: proc "contextless" (c: ^Cipher_State) {
	wipe(c.key[:])
	c^ = {}
}

@(private)
matches :: proc "contextless" (a, b: []u8) -> bool {
	return len(a) == len(b) && crypto.compare_constant_time(a, b) == 1
}

// The method of the crypt filter that `key` of the dictionary names.
@(private)
filter_method :: proc(s: ^Source, enc: u32, key: string) -> (method: Cipher, f: Failure) {
	p := &s.pool
	name := lookup(s, enc, key) or_return
	if is_null(p, name) || name_is(p.nodes[name].src, "Identity") {
		return .Identity, nil
	}
	if !is_name(p, name) {
		return .Identity, damaged("crypt-filter")
	}
	filters := lookup(s, enc, "CF") or_return
	node := p.nodes[filters]
	if node.kind != .Dict {
		return .Identity, damaged("crypt-filter")
	}
	found := NULL_NODE
	for i := 0; i + 1 < int(node.count); i += 2 {
		if names_equal(p.nodes[p.kids[int(node.first) + i]].src, p.nodes[name].src) {
			found = p.kids[int(node.first) + i + 1]
		}
	}
	entry := resolve(s, found) or_return
	if p.nodes[entry].kind != .Dict {
		return .Identity, damaged("crypt-filter")
	}
	cfm := lookup(s, entry, "CFM") or_return
	switch {
	case name_is(p.nodes[cfm].src, "V2"):
		return .Rc4, nil
	case name_is(p.nodes[cfm].src, "AESV2"):
		return .Aes128, nil
	case name_is(p.nodes[cfm].src, "AESV3"):
		return .Aes256, nil
	}
	return .Identity, unsupported("encryption")
}

// A string entry of the encryption dictionary with at least `need` bytes.
@(private)
crypt_string :: proc(s: ^Source, enc: u32, key: string, need: int, out: ^[dynamic]u8) -> Failure {
	p := &s.pool
	n := lookup(s, enc, key) or_return
	if !is_string(p, n) {
		return damaged("encryption-dictionary")
	}
	clear(out)
	if !decode_string(p.nodes[n].src, out) {
		return no_memory()
	}
	if len(out) < need {
		return damaged("encryption-dictionary")
	}
	return nil
}

@(private)
int_entry :: proc(s: ^Source, enc: u32, key: string, fallback: i64) -> (v: i64, f: Failure) {
	p := &s.pool
	n := lookup(s, enc, key) or_return
	if is_null(p, n) {
		return fallback, nil
	}
	value, good := node_int(p, n)
	if !good {
		return 0, damaged("encryption-dictionary")
	}
	return value, nil
}

@(private)
Crypt_Strings :: struct {
	o, u, oe, ue: [dynamic]u8,
}

// Revision 6: algorithm 2.A.
@(private)
open_r6 :: proc(s: ^Source, v: Crypt_Strings, password: []u8) -> bool {
	o, u := v.o[:48], v.u[:48]
	iv: [16]u8
	digest := hash_2b(password, u[32:40], nil)
	wrapped: []u8
	if matches(digest[:], u[:32]) {
		digest = hash_2b(password, u[40:48], nil)
		wrapped = v.ue[:32]
	} else {
		digest = hash_2b(password, o[32:40], u)
		if !matches(digest[:], o[:32]) {
			wipe(digest[:])
			return false
		}
		digest = hash_2b(password, o[40:48], u)
		wrapped = v.oe[:32]
	}
	copy(s.cipher.key[:], wrapped)
	cbc_decrypt(digest[:], iv[:], s.cipher.key[:32])
	wipe(digest[:])
	return true
}

// Revisions 3 and 4: algorithms 6 and 7.
@(private)
open_legacy :: proc(s: ^Source, v: Crypt_Strings, password: []u8, permissions: u32, revision: int) -> bool {
	n := s.cipher.key_len
	padded := pad_password(password)
	defer wipe(padded[:])
	for owner in 0 ..< 2 {
		if owner == 1 {
			// The owner value decrypts to the padded user password.
			key := legacy_owner_key(password)
			copy(padded[:], v.o[:32])
			rc4_rounds(key[:n], padded[:], true)
			wipe(key[:])
		}
		file := legacy_file_key(padded, v.o[:], permissions, s.id[:], revision, n, s.cipher.metadata)
		value := legacy_user_value(file[:n], s.id[:])
		good := matches(value[:], v.u[:16])
		if good {
			copy(s.cipher.key[:], file[:n])
		}
		wipe(file[:])
		if good {
			return true
		}
	}
	return false
}

@(private)
authenticate :: proc(s: ^Source, encrypt: u32, password: []u8) -> Failure {
	p := &s.pool
	enc := resolve(s, encrypt) or_return
	if p.nodes[enc].kind != .Dict {
		return damaged("encryption-dictionary")
	}
	filter := lookup(s, enc, "Filter") or_return
	if !name_is(p.nodes[filter].src, "Standard") {
		return unsupported("encryption")
	}
	version := int_entry(s, enc, "V", 0) or_return
	revision := int_entry(s, enc, "R", 0) or_return
	permissions := int_entry(s, enc, "P", 0) or_return
	metadata := lookup(s, enc, "EncryptMetadata") or_return
	s.cipher.metadata = string(p.nodes[metadata].src) != "false"

	switch {
	case version == 2 && revision == 3:
		bits := int_entry(s, enc, "Length", 40) or_return
		if bits < 40 || bits > 128 || bits % 8 != 0 {
			return damaged("encryption-dictionary")
		}
		s.cipher.key_len = int(bits / 8)
		s.cipher.stm, s.cipher.str = .Rc4, .Rc4
	case version == 4 && revision == 4:
		s.cipher.key_len = 16
		s.cipher.stm = filter_method(s, enc, "StmF") or_return
		s.cipher.str = filter_method(s, enc, "StrF") or_return
		if s.cipher.stm == .Aes256 || s.cipher.str == .Aes256 {
			return unsupported("encryption")
		}
	case version == 5 && revision == 6:
		s.cipher.key_len = 32
		s.cipher.stm = filter_method(s, enc, "StmF") or_return
		s.cipher.str = filter_method(s, enc, "StrF") or_return
		for m in ([2]Cipher{s.cipher.stm, s.cipher.str}) {
			if m != .Aes256 && m != .Identity {
				return unsupported("encryption")
			}
		}
	case:
		return unsupported("encryption")
	}

	v: Crypt_Strings
	a := s.allocator
	err: bool
	for list in ([4]^[dynamic]u8{&v.o, &v.u, &v.oe, &v.ue}) {
		made, e := make([dynamic]u8, 0, 64, a)
		list^ = made
		if e != nil {
			err = true
		}
	}
	defer {
		delete(v.o)
		delete(v.u)
		delete(v.oe)
		delete(v.ue)
	}
	if err {
		return no_memory()
	}
	need := 48 if revision == 6 else 32
	crypt_string(s, enc, "O", need, &v.o) or_return
	crypt_string(s, enc, "U", need, &v.u) or_return
	good: bool
	if revision == 6 {
		crypt_string(s, enc, "OE", 32, &v.oe) or_return
		crypt_string(s, enc, "UE", 32, &v.ue) or_return
		good = open_r6(s, v, password)
	} else {
		good = open_legacy(s, v, password, u32(u64(permissions) & 0xFFFF_FFFF), int(revision))
	}
	if !good {
		return Fault{status = .Wrong_Password, code = "password"}
	}
	s.cipher.active = true
	return nil
}

// Appends the plain bytes of one encrypted string or stream to `out`.
@(private)
decrypt_data :: proc(s: ^Source, method: Cipher, num: u32, data: []u8, out: ^[dynamic]u8) -> Failure {
	if method == .Identity || len(data) == 0 {
		if !push_bytes(out, data) {
			return no_memory()
		}
		return nil
	}
	key, n := object_key(method, s.cipher.key[:s.cipher.key_len], num, u32(s.objs[num].gen))
	defer wipe(key[:])
	if method == .Rc4 {
		start := len(out)
		if !push_bytes(out, data) {
			return no_memory()
		}
		rc4(key[:n], out^[start:])
		return nil
	}
	if len(data) % 16 != 0 || len(data) < 32 {
		return damaged("cipher-data")
	}
	start := len(out)
	if !push_bytes(out, data[16:]) {
		return no_memory()
	}
	cbc_decrypt(key[:n], data[:16], out^[start:])
	padding := int(out^[len(out) - 1])
	if padding < 1 || padding > 16 {
		return damaged("cipher-data")
	}
	resize(out, len(out) - padding)
	return nil
}

// Whether a stream dictionary has a /Crypt filter.
@(private)
has_crypt_filter :: proc(s: ^Source, dict: u32) -> (found: bool, f: Failure) {
	p := &s.pool
	filter := lookup(s, dict, "Filter") or_return
	node := p.nodes[filter]
	if node.kind == .Array {
		for i in 0 ..< int(node.count) {
			item := resolve(s, p.kids[int(node.first) + i]) or_return
			if name_is(p.nodes[item].src, "Crypt") {
				return true, nil
			}
		}
		return false, nil
	}
	return name_is(node.src, "Crypt"), nil
}

// Appends the plain payload of stream `num` to `out`.
@(private)
decrypt_payload :: proc(s: ^Source, num, dict: u32, raw: []u8, out: ^[dynamic]u8) -> Failure {
	p := &s.pool
	crypt := has_crypt_filter(s, dict) or_return
	if crypt {
		return unsupported("crypt-filter")
	}
	method := s.cipher.stm
	if !s.cipher.metadata {
		type := lookup(s, dict, "Type") or_return
		if name_is(p.nodes[type].src, "Metadata") {
			method = .Identity
		}
	}
	return decrypt_data(s, method, num, raw, out)
}
