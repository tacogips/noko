package pdfwrite

// The encryption of one output: its keys and dictionary, and the strings and
// payloads sealed under them.

@(private)
random_iv :: proc(e: ^Emitter, dst: []u8) {
	if e.iv_at + len(dst) > IV_BLOCK {
		e.rng.fill(e.rng.ctx, e.ivs[:])
		e.iv_at = 0
	}
	copy(dst, e.ivs[e.iv_at:])
	e.iv_at += len(dst)
}

// dst = IV ++ CBC(PKCS#7(data)) under the key of the current output object.
@(private)
seal :: proc(j: ^Job, data: []u8, dst: ^[dynamic]u8) -> Failure {
	clear(dst)
	total := 16 + padded_len(len(data))
	if total > j.out.limit {
		return limited("output")
	}
	if err := resize(dst, total); err != nil {
		return no_memory()
	}
	buf := dst^[:]
	random_iv(j.e, buf[:16])
	copy(buf[16:], data)
	pad := u8(total - 16 - len(data))
	for i in 16 + len(data) ..< total {
		buf[i] = pad
	}
	cbc_encrypt(j.crypt.object_key[:j.crypt.object_key_n], buf[:16], buf[16:])
	return nil
}

// Writes a string whose plain bytes are `data`, as hex.
@(private)
emit_bytes_string :: proc(j: ^Job, data: []u8) -> Failure {
	if !j.encrypting {
		put_hex(&j.out, data)
		return nil
	}
	seal(j, data, &j.e.text_sealed) or_return
	put_hex(&j.out, j.e.text_sealed[:])
	return nil
}

// A string token of the input. It is copied byte for byte unless it must be
// decrypted or encrypted.
@(private)
emit_string :: proc(j: ^Job, c: Ctx, token: []u8) -> Failure {
	s := &j.e.sources[c.src]
	decrypting := s.cipher.active && !c.plain && s.cipher.str != .Identity
	if !decrypting && !j.encrypting {
		put(&j.out, token)
		return nil
	}
	clear(&j.e.text_in)
	if !decode_string(token, &j.e.text_in) {
		return no_memory()
	}
	data := j.e.text_in[:]
	if decrypting {
		clear(&j.e.text_out)
		decrypt_data(s, s.cipher.str, c.owner, data, &j.e.text_out) or_return
		data = j.e.text_out[:]
	}
	return emit_bytes_string(j, data)
}

// Keys and verification values of an encrypted output.
@(private)
setup_crypt :: proc(j: ^Job, req: ^Encrypt_Request) -> Failure {
	e := j.e
	k := &j.crypt
	e.rng.fill(e.rng.ctx, k.id[:])
	generated: [64]u8
	owner := req.owner
	if !req.has_owner {
		random: [32]u8
		e.rng.fill(e.rng.ctx, random[:])
		digits := "0123456789abcdef"
		for b, i in random {
			generated[2 * i] = digits[b >> 4]
			generated[2 * i + 1] = digits[b & 15]
		}
		wipe(random[:])
		owner = generated[:32] if req.algorithm == .Aes_128 else generated[:]
	}
	defer wipe(generated[:])
	switch req.algorithm {
	case .Aes_256:
		k.cipher = .Aes256
		k.key_len = 32
		salts: [32]u8 // user validation, user key, owner validation, owner key
		e.rng.fill(e.rng.ctx, k.key[:])
		e.rng.fill(e.rng.ctx, salts[:])
		iv: [16]u8

		digest := hash_2b(req.user, salts[0:8], nil)
		copy(k.u[:32], digest[:])
		copy(k.u[32:48], salts[0:16])
		digest = hash_2b(req.user, salts[8:16], nil)
		k.ue = k.key
		cbc_encrypt(digest[:], iv[:], k.ue[:])

		digest = hash_2b(owner, salts[16:24], k.u[:])
		copy(k.o[:32], digest[:])
		copy(k.o[32:48], salts[16:32])
		digest = hash_2b(owner, salts[24:32], k.u[:])
		k.oe = k.key
		cbc_encrypt(digest[:], iv[:], k.oe[:])
		wipe(digest[:])

		permissions := le32(PERMISSIONS)
		copy(k.perms[0:4], permissions[:])
		k.perms[4], k.perms[5], k.perms[6], k.perms[7] = 0xFF, 0xFF, 0xFF, 0xFF
		k.perms[8], k.perms[9], k.perms[10], k.perms[11] = 'T', 'a', 'd', 'b'
		e.rng.fill(e.rng.ctx, k.perms[12:16])
		ecb_encrypt_block(k.key[:], &k.perms)
	case .Aes_128:
		k.cipher = .Aes128
		k.key_len = 16
		value := legacy_owner_value(owner, req.user, 16)
		copy(k.o[:32], value[:])
		file := legacy_file_key(pad_password(req.user), k.o[:32], PERMISSIONS, k.id[:], 4, 16, true)
		copy(k.key[:16], file[:])
		u := legacy_user_value(file[:], k.id[:])
		copy(k.u[:16], u[:])
		wipe(file[:])
	}
	return nil
}

@(private)
emit_encrypt_dictionary :: proc(j: ^Job) {
	k := &j.crypt
	if k.cipher == .Aes256 {
		puts(&j.out, "<< /Filter /Standard /V 5 /R 6 /Length 256 /CF << /StdCF << /CFM /AESV3 /AuthEvent /DocOpen /Length 32 >> >> /StmF /StdCF /StrF /StdCF /O ")
		put_hex(&j.out, k.o[:])
		puts(&j.out, " /U ")
		put_hex(&j.out, k.u[:])
		puts(&j.out, " /OE ")
		put_hex(&j.out, k.oe[:])
		puts(&j.out, " /UE ")
		put_hex(&j.out, k.ue[:])
		puts(&j.out, " /Perms ")
		put_hex(&j.out, k.perms[:])
		puts(&j.out, " /P -4 /EncryptMetadata true >>")
		return
	}
	puts(&j.out, "<< /Filter /Standard /V 4 /R 4 /Length 128 /CF << /StdCF << /CFM /AESV2 /AuthEvent /DocOpen /Length 16 >> >> /StmF /StdCF /StrF /StdCF /O ")
	put_hex(&j.out, k.o[:32])
	puts(&j.out, " /U ")
	put_hex(&j.out, k.u[:32])
	puts(&j.out, " /P -4 >>")
}
