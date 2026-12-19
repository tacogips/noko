package agentusage

import "core:math"
import agent "../../vendor/miko/agent"

// Exact binary64 -> u64 nanodollars, rounding value*10^9 to nearest,
// ties to even. Returns (nano, Applied) or (0, Range|Invalid_Usage).
// Positive values rounding to zero are Range, never silent free spend.
cost_nano_from_usd :: proc(v: f64) -> (u64, Status) {
	bits := transmute(u64)v
	sign := (bits >> 63) & 1
	exp_field := u64((bits >> 52) & 0x7ff)
	frac := bits & ((u64(1) << 52) - 1)
	if exp_field == 0x7ff {
		return 0, .Invalid_Usage // NaN or infinity
	}
	sig: u64
	exp: i64
	if exp_field == 0 {
		sig = frac
		exp = -1074
	} else {
		sig = frac | (u64(1) << 52)
		exp = i64(exp_field) - 1075
	}
	if sig == 0 {
		return 0, .Applied // both signed zeros canonicalize to zero
	}
	if sign == 1 {
		return 0, .Invalid_Usage
	}
	scaled := u128(sig) * u128(NANO_SCALE)
	result: u128
	if exp >= 0 {
		e := u64(exp)
		if e >= 128 {
			return 0, .Range
		}
		if scaled > (u128(max(u64)) >> uint(e)) {
			return 0, .Range
		}
		result = scaled << uint(e)
	} else {
		k := u64(-exp)
		q: u128
		r: u128
		half: u128
		half_big := false
		if k >= 128 {
			q = 0
			r = scaled
			half_big = true // 2^(k-1) exceeds any r here
		} else {
			q = scaled >> uint(k)
			if k == 0 {
				r = 0
				half = 0
			} else {
				r = scaled & ((u128(1) << uint(k)) - 1)
				half = u128(1) << uint(k - 1)
			}
		}
		round_up := false
		if !half_big {
			if r > half || (r == half && (q & 1) == 1) {
				round_up = true
			}
		}
		result = q
		if round_up {
			result = q + 1
		}
	}
	if result == 0 || result > u128(max(u64)) {
		return 0, .Range
	}
	return u64(result), .Applied
}

// Canonicalize a reported usage into a Sample. Absent storage is ignored
// (zeroed) regardless of garbage/NaN there. Status is Applied, Invalid_Usage
// or Range.
canonical_sample :: proc(u: agent.Usage) -> (Sample, Status) {
	known: bit_set[agent.Usage_Field] = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Used, .Context_Window, .Cost_USD}
	if u.present - known != {} {
		return {}, .Invalid_Usage
	}
	out: Sample
	out.present = {}
	if .Input in u.present {
		out.present += {.Input}
		out.input_tokens = u.input_tokens
	}
	if .Output in u.present {
		out.present += {.Output}
		out.output_tokens = u.output_tokens
	}
	if .Cached_Input in u.present {
		out.present += {.Cached_Input}
		out.cached_input_tokens = u.cached_input_tokens
	}
	if .Total in u.present {
		out.present += {.Total}
		out.total_tokens = u.total_tokens
	}
	if .Reasoning_Output in u.present {
		out.present += {.Reasoning_Output}
		out.reasoning_output_tokens = u.reasoning_output_tokens
	}
	if .Context_Used in u.present {
		out.present += {.Context_Used}
		out.context_used = u.context_used
	}
	if .Context_Window in u.present {
		out.present += {.Context_Window}
		out.context_window = u.context_window
	}
	if .Cost_USD in u.present {
		if math.is_nan(u.cost_usd) || math.is_inf(u.cost_usd) {
			return {}, .Invalid_Usage
		}
		nano, st := cost_nano_from_usd(u.cost_usd)
		if st != .Applied {
			return {}, st
		}
		out.present += {.Cost_USD}
		out.cost_nano = nano
	}
	return out, .Applied
}

sample_is_empty :: proc(s: Sample) -> bool {
	return s.present == {}
}

add_value :: proc(s: Sample, f: Add_Field) -> (u64, bool) {
	switch f {
	case .Input:           return s.input_tokens, .Input in s.present
	case .Output:          return s.output_tokens, .Output in s.present
	case .Cached_Input:    return s.cached_input_tokens, .Cached_Input in s.present
	case .Total:           return s.total_tokens, .Total in s.present
	case .Reasoning_Output: return s.reasoning_output_tokens, .Reasoning_Output in s.present
	case .Cost:            return s.cost_nano, .Cost_USD in s.present
	}
	return 0, false
}

sample_equal :: proc(a, b: Sample) -> bool {
	return a == b
}
