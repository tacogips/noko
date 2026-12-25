#+test
package pdfwrite

import "base:runtime"
import "core:crypto/aes"
import "core:crypto/legacy/md5"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
hex_bytes :: proc(text: string) -> []u8 {
	out := make([]u8, len(text) / 2, context.temp_allocator)
	for i in 0 ..< len(out) {
		out[i] = u8(hex_value(text[2 * i]) * 16 + hex_value(text[2 * i + 1]))
	}
	return out
}

@(test)
test_crypto_vectors :: proc(t: ^testing.T) {
	// FIPS-197 appendix C.1 and C.3.
	key128 := hex_bytes("000102030405060708090a0b0c0d0e0f")
	key256 := hex_bytes("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
	block: [16]u8
	copy(block[:], hex_bytes("00112233445566778899aabbccddeeff"))
	one := block
	ecb_encrypt_block(key128, &one)
	testing.expect_value(t, string(one[:]), string(hex_bytes("69c4e0d86a7b0430d8cdb78070b4c55a")))
	two := block
	ecb_encrypt_block(key256, &two)
	testing.expect_value(t, string(two[:]), string(hex_bytes("8ea2b7ca516745bfeafc49904b496089")))

	plaintext: [9]u8
	copy(plaintext[:], "Plaintext")
	key_word := [3]u8{'K', 'e', 'y'}
	rc4(key_word[:], plaintext[:])
	testing.expect_value(t, string(plaintext[:]), string(hex_bytes("BBF316E8D940AF0AD3")))

	// SP 800-38A F.2.1, the first two blocks.
	key := hex_bytes("2b7e151628aed2a6abf7158809cf4f3c")
	iv := hex_bytes("000102030405060708090a0b0c0d0e0f")
	plain := hex_bytes("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51")
	cipher := hex_bytes("7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b2")
	work: [32]u8
	copy(work[:], plain)
	cbc_encrypt(key, iv, work[:])
	testing.expect_value(t, string(work[:]), string(cipher))
	cbc_decrypt(key, iv, work[:])
	testing.expect_value(t, string(work[:]), string(plain))
}

@(private = "file")
secret_file :: proc() -> []u8 {
	return build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /Perms << /DocMDP 6 0 R >> >>",
			"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
			"<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>",
			stream_object("PLAIN-MARKER"),
			"<< /Title (PLAIN-TITLE) >>",
			"<< /Type /Sig /ByteRange [0 1 2 3] /Contents <0123ABCD> >>",
		},
		{root = "/Root 1 0 R", extra = "/Info 5 0 R"},
	)
}

@(test)
test_encrypt_round_trip :: proc(t: ^testing.T) {
	user_text, owner_text := "user pw", "owner pw"
	for algorithm in Algorithm {
		locked: Output
		defer output_destroy(&locked)
		{
			s: Session
			defer session_close(&s)
			testing.expect(t, session_open(&s, {secret_file()}) == nil)
			request := Encrypt_Request {
				algorithm = algorithm,
				user      = transmute([]u8)user_text,
				owner     = transmute([]u8)owner_text,
				has_owner = true,
			}
			f: Failure
			locked, f = emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s), encrypt = &request})
			testing.expect(t, f == nil)
		}
		data := locked.buf[:]
		testing.expect(t, !has(data, "PLAIN-MARKER"))
		testing.expect(t, !has(data, "PLAIN-TITLE"))
		testing.expect(t, has(data, "/Contents <0123ABCD>"))
		testing.expect(t, has(data, "/Encrypt "))
		{
			s: Session
			defer session_close(&s)
			expect_fault(t, session_open(&s, {data}), .Password_Required, "encrypted")
		}
		{
			s: Session
			defer session_close(&s)
			expect_fault(t, session_open(&s, {data}, "nope", true), .Wrong_Password, "password")
		}
		for password in ([]string{user_text, owner_text}) {
			s: Session
			defer session_close(&s)
			f := session_open(&s, {data}, password, true)
			testing.expectf(t, f == nil, "%v %v: %v", algorithm, password, f)
			if f != nil {
				continue
			}
			open, g := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
			defer output_destroy(&open)
			testing.expect(t, g == nil)
			testing.expect(t, has(open.buf[:], "PLAIN-MARKER"))
			// A decrypted string is written in hex.
			testing.expect(t, has(open.buf[:], "<504C41494E2D5449544C45>"))
			testing.expect(t, has(open.buf[:], "/Contents <0123ABCD>"))
			testing.expect(t, !has(open.buf[:], "/Encrypt"))
		}
	}
}

// The first hex string after `marker`.
@(private = "file")
hex_after :: proc(data: []u8, marker: string) -> []u8 {
	text := string(data)
	at := strings.index(text, marker)
	if at < 0 {
		return nil
	}
	rest := text[at + len(marker):]
	end := strings.index(rest, ">")
	if end < 0 {
		return nil
	}
	return hex_bytes(rest[:end])
}

@(private = "file")
digest_of :: proc(parts: ..[]u8) -> (out: [16]u8) {
	c: md5.Context
	md5.init(&c)
	for part in parts {
		md5.update(&c, part)
	}
	md5.final(&c, out[:])
	return
}

// The key is derived here from the output, by algorithms 2 and 1.
@(test)
test_aes128_string_opens_with_new_number :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /Extra 5 0 R >>",
			"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
			"<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>",
			stream_object("content"),
			"(SECRET-STRING)",
		},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	user_text := "pw"
	request := Encrypt_Request{algorithm = .Aes_128, user = transmute([]u8)user_text}
	out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s), encrypt = &request})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	data := out.buf[:]

	padding := [32]u8 {
		0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
		0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
	}
	padded: [32]u8
	n := copy(padded[:], user_text)
	copy(padded[n:], padding[:])
	owner := hex_after(data, "/O <")
	id := hex_after(data, "/ID [<")
	testing.expect_value(t, len(owner), 32)
	testing.expect_value(t, len(id), 16)
	permissions := [4]u8{0xFC, 0xFF, 0xFF, 0xFF}
	key := digest_of(padded[:], owner, permissions[:], id)
	for _ in 0 ..< 50 {
		key = digest_of(key[:])
	}
	// The string is object 4 of the output and object 5 of the input.
	suffix := [9]u8{4, 0, 0, 0, 0, 's', 'A', 'l', 'T'}
	object := digest_of(key[:], suffix[:])

	body := object_text(data, 4)
	testing.expect_value(t, len(body), 66)
	if len(body) != 66 {
		return
	}
	sealed := hex_bytes(body[1:65])
	ctx: aes.Context_ECB
	aes.init_ecb(&ctx, object[:])
	defer aes.reset_ecb(&ctx)
	plain: [16]u8
	aes.decrypt_ecb(&ctx, plain[:], sealed[16:32])
	for i in 0 ..< 16 {
		plain[i] ~= sealed[i]
	}
	// 13 bytes and three bytes of padding.
	testing.expect_value(t, string(plain[:13]), "SECRET-STRING")
	testing.expect_value(t, string(plain[13:]), "\x03\x03\x03")
}

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
	failed:  bool,
}

@(private = "file")
failing_allocator :: proc(f: ^Failing) -> mem.Allocator {
	return mem.Allocator {
		data = f,
		procedure = proc(
			data: rawptr,
			mode: mem.Allocator_Mode,
			size, alignment: int,
			old_memory: rawptr,
			old_size: int,
			loc: runtime.Source_Code_Location,
		) -> ([]byte, mem.Allocator_Error) {
			f := (^Failing)(data)
			#partial switch mode {
			case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
				if size > 0 {
					if f.left == 0 {
						f.failed = true
						return nil, .Out_Of_Memory
					}
					f.left -= 1
				}
			}
			return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
		},
	}
}

@(test)
test_each_allocation_failure :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R /AcroForm << /Fields [7 0 R] >> /Names << /Dests << /Names [(here) [3 0 R /Fit]] >> >> >>",
			"<< /Type /Pages /Kids [3 0 R] /Count 1 /Resources << >> >>",
			"<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [7 0 R] >>",
			stream_object("content"),
			"<< /Type /Outlines /First 6 0 R >>",
			"<< /Title (one) /Dest (here) >>",
			"<< /Subtype /Widget /FT /Tx /T (f) /Kids [8 0 R] >>",
			"<< /Subtype /Widget /Parent 7 0 R >>",
		},
	)
	user_text := "pw"
	finished := false
	for n in 0 ..< 10_000 {
		failing := Failing{backing = context.allocator, left = n}
		a := failing_allocator(&failing)
		budget: Budget
		sources: [1]Source
		emitter: Emitter
		seed: u8
		f := source_open(&sources[0], input, false, nil, &budget, a)
		if f == nil {
			f = emitter_init(&emitter, sources[:], Rng{ctx = &seed, fill = counter_fill}, &budget, a)
		}
		if f == nil {
			request := Encrypt_Request{algorithm = .Aes_128, user = transmute([]u8)user_text}
			out: Output
			out, f = emitter_write(&emitter, Plan{mode = .Subset, picks = picks_of(0), encrypt = &request})
			output_destroy(&out)
		}
		emitter_destroy(&emitter)
		source_close(&sources[0])
		if !failing.failed {
			testing.expectf(t, f == nil, "%v", f)
			finished = true
			break
		}
		testing.expectf(t, status_of(f) == .No_Memory, "allocation %d: %v", n, f)
		if status_of(f) != .No_Memory {
			break
		}
	}
	testing.expect(t, finished)
}
