package pdfwrite

// The primitives and the password algorithms of the standard security handler
// (ISO 32000-1 algorithms 1 to 7, ISO 32000-2 algorithms 2.A, 2.B and 10).
// Keys and working buffers are wiped with zero_explicit.

import "core:crypto"
import "core:crypto/aes"
import "core:crypto/legacy/md5"
import "core:crypto/sha2"

// The padding string of algorithm 2.
@(private, rodata)
PASSWORD_PAD := [32]u8 {
	0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
	0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
}

// All permissions, the /P value -4.
@(private)
PERMISSIONS :: u32(0xFFFF_FFFC)

// The longest password algorithm 2.B reads.
@(private)
MAX_R6_PASSWORD :: 127

// 64 * (127 password + 64 key + 48 user value).
@(private)
HASH_BUFFER :: 15_296

@(private)
wipe :: proc "contextless" (data: []u8) {
	if len(data) > 0 {
		crypto.zero_explicit(raw_data(data), len(data))
	}
}

// CBC encryption in place; len(data) is a multiple of 16.
@(private)
cbc_encrypt :: proc(key, iv, data: []u8) {
	ctx: aes.Context_ECB
	aes.init_ecb(&ctx, key)
	defer aes.reset_ecb(&ctx)
	prev, block: [16]u8
	copy(prev[:], iv)
	for off := 0; off + 16 <= len(data); off += 16 {
		for i in 0 ..< 16 {
			block[i] = data[off + i] ~ prev[i]
		}
		aes.encrypt_ecb(&ctx, prev[:], block[:])
		copy(data[off:off + 16], prev[:])
	}
	wipe(block[:])
}

// CBC decryption in place; len(data) is a multiple of 16.
@(private)
cbc_decrypt :: proc(key, iv, data: []u8) {
	ctx: aes.Context_ECB
	aes.init_ecb(&ctx, key)
	defer aes.reset_ecb(&ctx)
	prev, cur, plain: [16]u8
	copy(prev[:], iv)
	for off := 0; off + 16 <= len(data); off += 16 {
		copy(cur[:], data[off:off + 16])
		aes.decrypt_ecb(&ctx, plain[:], cur[:])
		for i in 0 ..< 16 {
			data[off + i] = plain[i] ~ prev[i]
		}
		prev = cur
	}
	wipe(plain[:])
}

@(private)
ecb_encrypt_block :: proc(key: []u8, block: ^[16]u8) {
	ctx: aes.Context_ECB
	aes.init_ecb(&ctx, key)
	defer aes.reset_ecb(&ctx)
	out: [16]u8
	aes.encrypt_ecb(&ctx, out[:], block[:])
	block^ = out
}

// RC4 in place.
@(private)
rc4 :: proc "contextless" (key, data: []u8) {
	if len(key) == 0 {
		return
	}
	box: [256]u8
	for i in 0 ..< 256 {
		box[i] = u8(i)
	}
	j: u8
	for i in 0 ..< 256 {
		j += box[i] + key[i % len(key)]
		box[i], box[j] = box[j], box[i]
	}
	x, y: u8
	for k in 0 ..< len(data) {
		x += 1
		y += box[x]
		box[x], box[y] = box[y], box[x]
		data[k] ~= box[u8(box[x] + box[y])]
	}
	wipe(box[:])
}

@(private)
md5_of :: proc(parts: ..[]u8) -> (out: [16]u8) {
	c: md5.Context
	md5.init(&c)
	for p in parts {
		md5.update(&c, p)
	}
	md5.final(&c, out[:])
	return
}

@(private)
sha256_of :: proc(parts: ..[]u8) -> (out: [32]u8) {
	c: sha2.Context_256
	sha2.init_256(&c)
	for p in parts {
		sha2.update(&c, p)
	}
	sha2.final(&c, out[:])
	return
}

// Algorithm 2.B of ISO 32000-2 (revision 6). Longer passwords are truncated to
// 127 bytes, which keeps the repeated block inside the fixed buffer.
@(private)
hash_2b :: proc(password, salt, udata: []u8) -> (out: [32]u8) {
	pw := password[:min(len(password), MAX_R6_PASSWORD)]
	k: [64]u8
	klen := 32
	first := sha256_of(pw, salt, udata)
	copy(k[:], first[:])
	buf: [HASH_BUFFER]u8
	round := 0
	for {
		unit := copy(buf[:], pw)
		unit += copy(buf[unit:], k[:klen])
		unit += copy(buf[unit:], udata)
		total := unit
		for _ in 1 ..< 64 {
			total += copy(buf[total:], buf[:unit])
		}
		cbc_encrypt(k[:16], k[16:32], buf[:total])
		sum := 0
		for b in buf[:16] {
			sum += int(b)
		}
		switch sum % 3 {
		case 0:
			digest := sha256_of(buf[:total])
			copy(k[:], digest[:])
			klen = 32
		case 1:
			c: sha2.Context_512
			sha2.init_384(&c)
			sha2.update(&c, buf[:total])
			sha2.final(&c, k[:48])
			klen = 48
		case:
			c: sha2.Context_512
			sha2.init_512(&c)
			sha2.update(&c, buf[:total])
			sha2.final(&c, k[:64])
			klen = 64
		}
		round += 1
		if round >= 64 && int(buf[total - 1]) <= round - 32 {
			break
		}
	}
	copy(out[:], k[:32])
	wipe(k[:])
	wipe(buf[:])
	wipe(first[:])
	return
}

@(private)
pad_password :: proc "contextless" (password: []u8) -> (out: [32]u8) {
	n := copy(out[:], password)
	for i in 0 ..< 32 - n {
		out[n + i] = PASSWORD_PAD[i]
	}
	return
}

@(private)
le32 :: proc "contextless" (v: u32) -> [4]u8 {
	return {u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)}
}

// Algorithm 2: the file key of revisions 3 and 4 from a padded user password.
@(private)
legacy_file_key :: proc(padded: [32]u8, owner_value: []u8, permissions: u32, id: []u8, revision, key_len: int, metadata: bool) -> (key: [16]u8) {
	padded := padded
	p := le32(permissions)
	all := [4]u8{0xFF, 0xFF, 0xFF, 0xFF}
	extra: []u8
	if revision >= 4 && !metadata {
		extra = all[:]
	}
	key = md5_of(padded[:], owner_value[:32], p[:], id, extra)
	for _ in 0 ..< 50 {
		key = md5_of(key[:key_len])
	}
	wipe(padded[:])
	return
}

// Twenty RC4 passes with the key bytes xored with the pass number.
@(private)
rc4_rounds :: proc "contextless" (key, data: []u8, backwards: bool) {
	tmp: [16]u8
	n := copy(tmp[:], key)
	for step in 0 ..< 20 {
		i := 19 - step if backwards else step
		for k in 0 ..< n {
			tmp[k] = key[k] ~ u8(i)
		}
		rc4(tmp[:n], data)
	}
	wipe(tmp[:])
}

// Algorithm 5: the first 16 bytes of /U.
@(private)
legacy_user_value :: proc(key, id: []u8) -> (out: [16]u8) {
	pad := PASSWORD_PAD
	out = md5_of(pad[:], id)
	rc4_rounds(key, out[:], false)
	return
}

// The RC4 key of the owner value (algorithm 3 steps a to d).
@(private)
legacy_owner_key :: proc(owner: []u8) -> (out: [16]u8) {
	padded := pad_password(owner)
	out = md5_of(padded[:])
	for _ in 0 ..< 50 {
		out = md5_of(out[:])
	}
	wipe(padded[:])
	return
}

// Algorithm 3: /O.
@(private)
legacy_owner_value :: proc(owner, user: []u8, key_len: int) -> (out: [32]u8) {
	key := legacy_owner_key(owner)
	out = pad_password(user)
	rc4_rounds(key[:key_len], out[:], false)
	wipe(key[:])
	return
}

// Algorithm 1: the key of one object. AES-256 uses the file key itself.
@(private)
object_key :: proc(cipher: Cipher, file_key: []u8, num, gen: u32) -> (key: [32]u8, n: int) {
	if cipher == .Aes256 {
		n = copy(key[:], file_key)
		return
	}
	id := [5]u8{u8(num), u8(num >> 8), u8(num >> 16), u8(gen), u8(gen >> 8)}
	salt := [4]u8{'s', 'A', 'l', 'T'}
	extra: []u8
	if cipher == .Aes128 {
		extra = salt[:]
	}
	digest := md5_of(file_key, id[:], extra)
	n = min(len(file_key) + 5, 16)
	copy(key[:], digest[:n])
	wipe(digest[:])
	return
}
