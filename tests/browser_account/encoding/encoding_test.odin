package encoding

import "core:testing"
import wa "noko:webauth"

@(private="file")
Short :: struct {present: bool, capacity: int}

@(private="file")
Repeated :: struct {
	input_bytes, numerator, sextets, remaining_bits, encoded_bytes: int,
	short: Short,
	underscores: int,
	suffix: string,
}

@(private="file")
Mixed :: struct {input: [4]u8, width: int, text: string, short: Short}

@(private="file")
Decode :: struct {text: string, capacity: int, ok: bool, bytes: []u8}

@(private="file")
Beyond :: struct {
	input_bytes, numerator, encoded_bytes, underscores: int,
	suffix: string,
	maximum: int,
	within_bound: bool,
}

@(private="file")
Probe :: struct {id: string, value: union {Repeated, Mixed, Decode, Beyond}}

@(private="file")
matches_text :: proc(text: string, underscores: int, suffix: string) -> bool {
	if underscores < 0 || underscores > len(text) {return false}
	for i in 0 ..< underscores {
		if text[i] != '_' {return false}
	}
	return text[underscores:] == suffix
}

@(private="file")
compare_encode :: proc(
	buffer, src: []u8, width, underscores: int, suffix: string, short: Short,
) -> (field: string, matched: bool) {
	if width < 0 || width > len(buffer) || underscores < 0 || underscores > width ||
	   len(suffix) != width - underscores {
		return "shape", false
	}
	if short.present && (short.capacity < 0 || short.capacity >= width) {
		return "shape", false
	}
	if !short.present && short.capacity != 0 {return "shape", false}

	if wa.base64url_length(len(src)) != width {return "length", false}
	{
		dst := buffer[:width]
		for &b in dst {b = 165}
		text, ok := wa.base64url_encode(dst, src)
		if !ok {return "exact.ok", false}
		if len(text) != width {return "exact.length", false}
		if !matches_text(text, underscores, suffix) {return "exact.text", false}
		if !matches_text(string(dst), underscores, suffix) {return "exact.bytes", false}
	}

	if short.present {
		dst := buffer[:short.capacity]
		for &b in dst {b = 165}
		text, ok := wa.base64url_encode(dst, src)
		if ok {return "short.ok", false}
		if text != "" {return "short.text", false}
		for b in dst {
			if b != 165 {return "short.bytes", false}
		}
	}
	return "", true
}

@(private="file")
compare_encoding :: proc(row: Probe) -> (field: string, matched: bool) {
	source: [1024]u8
	encoded: [1366]u8
	decoded: [3]u8

	switch fixture in row.value {
	case Repeated:
		// The stream counts and numerator are fixture inputs to the proof.
		if fixture.input_bytes < 0 || fixture.input_bytes > 1023 ||
		   fixture.numerator < 0 || fixture.numerator > 4094 ||
		   fixture.sextets < 0 || fixture.sextets > 1364 ||
		   fixture.remaining_bits < 0 || fixture.remaining_bits >= 6 ||
		   fixture.encoded_bytes > 1364 ||
		   fixture.short.present != (fixture.encoded_bytes > 0) {
			return "shape", false
		}
		switch fixture.input_bytes {
		case 16:
			if fixture.encoded_bytes != 22 {return "shape", false}
		case 32:
			if fixture.encoded_bytes != 43 {return "shape", false}
		case 1023:
			if fixture.encoded_bytes != 1364 || fixture.numerator != 4094 {
				return "shape", false
			}
		}
		src := source[:fixture.input_bytes]
		for &b in src {b = 255}
		return compare_encode(encoded[:], src, fixture.encoded_bytes, fixture.underscores, fixture.suffix, fixture.short)
	case Mixed:
		if !fixture.short.present {return "shape", false}
		src := source[:len(fixture.input)]
		for b, i in fixture.input {src[i] = b}
		return compare_encode(encoded[:], src, fixture.width, 0, fixture.text, fixture.short)
	case Decode:
		if fixture.capacity < 0 || fixture.capacity > len(decoded) ||
		   len(fixture.text) == 0 || len(fixture.text) > 4 ||
		   len(fixture.bytes) > fixture.capacity ||
		   (fixture.ok && len(fixture.bytes) == 0) || (!fixture.ok && fixture.bytes != nil) {
			return "shape", false
		}
		dst := decoded[:fixture.capacity]
		n, ok := wa.base64url_decode(dst, fixture.text)
		if ok != fixture.ok {return "decode.ok", false}
		if fixture.ok {
			if n != len(fixture.bytes) {return "decode.n", false}
			for b, i in fixture.bytes {
				if dst[i] != b {return "decode.bytes", false}
			}
		}
		return "", true
	case Beyond:
		if fixture.input_bytes != len(source) || fixture.maximum != 4094 ||
		   fixture.numerator <= fixture.maximum || fixture.within_bound {
			return "shape", false
		}
		for &b in source {b = 255}
		return compare_encode(encoded[:], source[:], fixture.encoded_bytes, fixture.underscores, fixture.suffix, Short{})
	}
	return "shape", false
}

@(test)
account_bounds_encoding_vectors :: proc(t: ^testing.T) {
	// Preserve order for each control's first difference.
	probes := [?]Probe{
		{"encoding.0000", Repeated{0, 2, 0, 0, 0, Short{false, 0}, 0, ""}},
		{"encoding.0001", Repeated{1, 6, 1, 2, 2, Short{true, 1}, 1, "w"}},
		{"encoding.0002", Repeated{2, 10, 2, 4, 3, Short{true, 2}, 2, "8"}},
		{"encoding.0016", Repeated{16, 66, 21, 2, 22, Short{true, 21}, 21, "w"}},
		{"encoding.0032", Repeated{32, 130, 42, 4, 43, Short{true, 42}, 42, "8"}},
		{"encoding.1023", Repeated{1023, 4094, 1364, 0, 1364, Short{true, 1363}, 1364, ""}},
		{"encoding.mixed", Mixed{{0, 255, 239, 1}, 6, "AP_vAQ", Short{true, 5}}},
		{"encoding.decodeOneExact", Decode{"_w", 1, true, []u8{255}}},
		{"encoding.decodeTwoExact", Decode{"__8", 2, true, []u8{255, 255}}},
		{"encoding.rejectPaddingOne", Decode{"_w==", 3, false, nil}},
		{"encoding.rejectPaddingTwo", Decode{"__8=", 3, false, nil}},
		{"encoding.rejectSpareFour", Decode{"_x", 1, false, nil}},
		{"encoding.rejectSpareTwo", Decode{"__9", 2, false, nil}},
		{"encoding.beyondAuthBound", Beyond{1024, 4098, 1366, 1365, "w", 4094, false}},
	}

	completed, exacts, shorts, decodes := 0, 0, 0, 0
	for row in probes {
		field, matched := compare_encoding(row)
		if !testing.expectf(t, matched, "%s: %s", row.id, field) {return}
		completed += 1
		switch fixture in row.value {
		case Repeated:
			exacts += 1
			if fixture.short.present {shorts += 1}
		case Mixed:
			exacts += 1
			if fixture.short.present {shorts += 1}
		case Beyond:
			exacts += 1
		case Decode:
			decodes += 1
		}
	}
	testing.expectf(t, completed == 14 && exacts == 8 && shorts == 6 && decodes == 6,
	                "%s: %s", "encoding.beyondAuthBound", "counts")
}
