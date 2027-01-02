package voice

// Segmentation of 16 kHz mono i16 PCM with 10 ms RMS windows and 6 dB
// hysteresis. All buffers have a fixed size chosen at construction. A finished
// segment is lent to the sink before its storage is reused.

import "core:math"
import "core:mem"

WINDOW :: 160
SAMPLES_PER_MS :: 16

Config :: struct {
	threshold_db:                            f64,
	pre_roll_ms, min_speech_ms, silence_ms, max_ms: u64,
}

// The library defaults of the historical detector. The CLI defaults differ.
detector_defaults :: proc() -> Config {
	return Config{threshold_db = -45, pre_roll_ms = 200, min_speech_ms = 100, silence_ms = 500, max_ms = 30000}
}

// Saturating milliseconds to samples.
samples_of :: proc(ms: u64) -> int {
	if ms > u64(max(int)) / SAMPLES_PER_MS {return max(int)}
	return int(ms) * SAMPLES_PER_MS
}

// Pure production decisions. The detector and the model replay share them.

window_rms :: proc(pcm: []i16) -> f64 {
	if len(pcm) == 0 {return 0}
	sum := f64(0)
	for s in pcm {
		v := f64(s)
		sum += v * v
	}
	return math.sqrt(sum / f64(len(pcm))) / 32768
}

cutoff :: proc(threshold_db: f64, active: bool) -> f64 {
	delta := f64(active ? 6 : 0)
	return math.pow(10, (threshold_db - delta) / 20)
}

speech_at :: proc(rms, limit: f64) -> bool {
	when VOICE_MUTANT == "comparator" {
		return rms > limit
	} else {
		return rms >= limit
	}
}

suffix_bound :: proc(pre_roll, maximum: int) -> int {
	return min(pre_roll, maximum - 1)
}

take_count :: proc(remaining, maximum, used: int) -> int {
	return min(remaining, maximum - used)
}

finishes :: proc(used, maximum: int, speech: bool, silence, hangover: int) -> bool {
	when VOICE_MUTANT == "cap" {
		return used > maximum || (!speech && silence >= hangover)
	} else {
		return used == maximum || (!speech && silence >= hangover)
	}
}

emits :: proc(voiced, minimum: int) -> bool {
	return voiced >= minimum
}

// Receives one finished segment. The slice is valid only during the call.
// Returning false stops the detector with a failure.
Sink :: proc(user: rawptr, pcm: []i16) -> bool

Detector :: struct {
	threshold_db:                      f64,
	pre_max, min_speech, hangover, maximum: int,
	window:                            [WINDOW]i16,
	pending:                           int,
	ring:                              []i16,
	ring_start, ring_len:              int,
	segment:                           []i16,
	used, voiced, silence:             int,
	active:                            bool,
	allocator:                         mem.Allocator,
}

detector_init :: proc(d: ^Detector, config: Config, allocator := context.allocator) -> bool {
	d^ = {}
	if config.max_ms == 0 || config.max_ms > MAX_SEGMENT_MS {return false}
	d.allocator = allocator
	d.threshold_db = config.threshold_db
	d.maximum = samples_of(config.max_ms)
	d.pre_max = suffix_bound(samples_of(config.pre_roll_ms), d.maximum)
	d.min_speech = samples_of(config.min_speech_ms)
	d.hangover = samples_of(config.silence_ms)
	segment, err := make([]i16, d.maximum, allocator)
	if err != nil {return false}
	d.segment = segment
	if d.pre_max > 0 {
		ring, ring_err := make([]i16, d.pre_max, allocator)
		if ring_err != nil {
			delete(d.segment, allocator)
			d^ = {}
			return false
		}
		d.ring = ring
	}
	return true
}

detector_destroy :: proc(d: ^Detector) {
	if d.segment != nil {delete(d.segment, d.allocator)}
	if d.ring != nil {delete(d.ring, d.allocator)}
	d^ = {}
}

detector_push :: proc(d: ^Detector, pcm: []i16, sink: Sink, user: rawptr) -> bool {
	when VOICE_MUTANT == "drop_pending" {d.pending = 0}
	rest := pcm
	for len(rest) > 0 {
		n := min(WINDOW - d.pending, len(rest))
		copy(d.window[d.pending:], rest[:n])
		d.pending += n
		rest = rest[n:]
		if d.pending == WINDOW {
			d.pending = 0
			if !detector_window(d, d.window[:], sink, user) {return false}
		}
	}
	return true
}

// Classifies the short tail once and finishes an active segment once.
detector_flush :: proc(d: ^Detector, sink: Sink, user: rawptr) -> bool {
	if d.pending > 0 {
		n := d.pending
		d.pending = 0
		if !detector_window(d, d.window[:n], sink, user) {return false}
	}
	if d.active {
		when VOICE_MUTANT == "double_flush" {
			n := d.used
			if !detector_finish(d, sink, user) {return false}
			return n == 0 || sink(user, d.segment[:n])
		} else {
			return detector_finish(d, sink, user)
		}
	}
	return true
}

@(private)
detector_window :: proc(d: ^Detector, frame: []i16, sink: Sink, user: rawptr) -> bool {
	speech := speech_at(window_rms(frame), cutoff(d.threshold_db, d.active))
	if !d.active && speech {
		d.active = true
		// The pre-roll suffix moves first, oldest sample first, and is not voiced.
		for k in 0 ..< d.ring_len {
			at := k
			when VOICE_MUTANT == "reorder" {at = d.ring_len - 1 - k}
			d.segment[d.used] = d.ring[(d.ring_start + at) % len(d.ring)]
			d.used += 1
		}
		d.ring_start, d.ring_len = 0, 0
	}
	if !d.active {
		for s in frame {
			if d.pre_max == 0 {break}
			if d.ring_len < d.pre_max {
				d.ring[(d.ring_start + d.ring_len) % d.pre_max] = s
				d.ring_len += 1
			} else {
				d.ring[d.ring_start] = s
				d.ring_start = (d.ring_start + 1) % d.pre_max
			}
		}
		return true
	}
	rest := frame
	for len(rest) > 0 && d.active {
		take := take_count(len(rest), d.maximum, d.used)
		if take <= 0 {return false}
		copy(d.segment[d.used:], rest[:take])
		d.used += take
		rest = rest[take:]
		if speech {
			d.voiced += take
			d.silence = 0
		} else {
			d.silence += take
		}
		if finishes(d.used, d.maximum, speech, d.silence, d.hangover) {
			when VOICE_MUTANT == "ignore_sink" {
				_ = detector_finish(d, sink, user)
			} else {
				if !detector_finish(d, sink, user) {return false}
			}
			// A split speech window continues at once. Remaining silence is dropped.
			if speech && len(rest) > 0 {d.active = true}
		}
	}
	return true
}

@(private)
detector_finish :: proc(d: ^Detector, sink: Sink, user: rawptr) -> bool {
	keep := emits(d.voiced, d.min_speech)
	n := d.used
	d.active = false
	d.used, d.voiced, d.silence = 0, 0, 0
	if keep && n > 0 {return sink(user, d.segment[:n])}
	return true
}
