package mediatool

@(private)
be16 :: proc(src: []u8) -> int {
	return int(src[0]) << 8 | int(src[1])
}

// Baseline JPEG as emitted by the fixed mjpeg encoder. Walk each header and
// the complete scan, including stuffed bytes and restart markers.
@(private)
jpeg_valid :: proc(src: []u8, wanted_width: int) -> bool {
	if len(src) < 16 || len(src) > JPEG_CAP || src[0] != 0xff || src[1] != 0xd8 {return false}
	at := 2
	frame, scan, quant, huffman := false, false, false, false
	for at < len(src) {
		if src[at] != 0xff {
			if !scan {return false}
			at += 1
			continue
		}
		for at < len(src) && src[at] == 0xff {at += 1}
		if at == len(src) {return false}
		mark := src[at]
		at += 1
		if scan {
			if mark == 0xd9 {return at == len(src)}
			if mark == 0 || 0xd0 <= mark && mark <= 0xd7 {continue}
			return false
		}
		if len(src) - at < 2 {return false}
		n := be16(src[at:])
		if n < 2 || n > len(src) - at {return false}
		body := src[at + 2:at + n]
		switch {
		case mark == 0xc0:
			if frame || len(body) < 6 || body[0] != 8 || be16(body[1:]) == 0 ||
			   be16(body[3:]) != wanted_width || len(body) != 6 + 3 * int(body[5]) {return false}
			frame = body[5] == 1 || body[5] == 3
			if !frame {return false}
		case mark == 0xdb: quant = len(body) >= 65
		case mark == 0xc4: huffman = len(body) >= 18
		case mark == 0xda:
			if !frame || !quant || !huffman || len(body) < 4 || len(body) != 4 + 2 * int(body[0]) {return false}
			scan = true
		case mark == 0xdd, mark == 0xfe, mark >= 0xe0 && mark <= 0xef:
		case: return false
		}
		at += n
	}
	return false
}

@(private)
mp3_valid :: proc(src: []u8) -> bool {
	if len(src) < 4 || len(src) > MP3_CAP {return false}
	at := 0
	if len(src) >= 10 && string(src[:3]) == "ID3" {
		if src[3] != 3 && src[3] != 4 || src[5] != 0 {return false}
		size := 0
		for byte in src[6:10] {
			if byte > 127 {return false}
			size = size * 128 + int(byte)
		}
		if size > len(src) - 14 {return false}
		at = 10 + size
	}
	frames := 0
	for at < len(src) {
		if len(src) - at < 4 || src[at] != 0xff || src[at + 1] & 0xe6 != 0xe2 {return false}
		version := (src[at + 1] >> 3) & 3
		rate_i := (src[at + 2] >> 2) & 3
		code := src[at + 2] >> 4
		if version == 1 || rate_i == 3 || code == 0 || code == 15 {return false}
		rates := [3]int{44100, 48000, 32000}
		low := [16]int{0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0}
		high := [16]int{0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0}
		rate := rates[rate_i]
		lower := version != 3
		if lower {rate /= 2}
		if version == 0 {rate /= 2}
		pad := int((src[at + 2] >> 1) & 1)
		n := (72000 * low[code] if lower else 144000 * high[code]) / rate + pad
		if n < 4 || n > len(src) - at {return false}
		at += n
		frames += 1
	}
	return frames != 0
}
