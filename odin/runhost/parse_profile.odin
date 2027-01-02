package runhost

// Pure argv grammar for launch-profile mode behind `noko workflow run` and
// `noko workflow resume`:
//
//   --authorize-launch --workdir WD --default-profile ID
//   --profile ID EXECUTABLE PRIVATE_ROOT [--grant-model MODEL]
//                                          (one to three, distinct IDs)
//
// Run additionally accepts the existing --max-steps N and --deadline-ms N
// before the one trailing FILE. Resume repeats the whole grant and takes no
// operand. Legacy grant tokens (--claude, --home, --model, --allow-model) are
// refused in this mode, and a profile token is refused in legacy mode.
// Nothing is opened; the selected executables and roots are validated by the
// host preflight.

import fr "../flowrun"
import ms "../modelswitch"

Profile_Arg :: struct {
	id:           ms.Profile_ID,
	executable:   string, // borrows argv
	private_root: string, // borrows argv
	model:        string, // borrows argv; --grant-model, empty when a resume omits it
}

@(private)
contains_profile_flag :: proc(rest: []string) -> bool {
	for t in rest {
		if t == "--profile" || t == "--default-profile" {
			return true
		}
	}
	return false
}

@(private)
decimal_in :: proc(s: string, lo, hi: u64) -> (u64, bool) {
	if len(s) == 0 || len(s) > 20 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, v >= lo && v <= hi
}

@(private)
path_arg_ok :: proc(s: string) -> bool {
	return len(s) > 1 && s[0] == '/' && root_spelling_ok(s)
}

@(private)
parse_profile_grants :: proc(req: Request, rest: []string) -> (Request, Parse_Kind) {
	out := req
	have_auth, have_workdir, have_default, have_file := false, false, false, false
	have_steps, have_deadline := false, false
	default_name: string
	i := 0
	for i < len(rest) {
		tok := rest[i]
		if have_file || len(tok) == 0 || !no_nul(tok) {
			return {}, .Usage
		}
		if tok[0] != '-' {
			if out.op != .Run || out.has_snapshot {
				return {}, .Usage
			}
			have_file = true
			out.file = tok
			i += 1
			continue
		}
		switch tok {
		case "--authorize-launch":
			if have_auth {
				return {}, .Usage
			}
			have_auth = true
			i += 1
		case "--workdir":
			if have_workdir || i + 1 >= len(rest) || !path_arg_ok(rest[i + 1]) {
				return {}, .Usage
			}
			have_workdir = true
			out.workdir = rest[i + 1]
			i += 2
		case "--default-profile":
			if have_default || i + 1 >= len(rest) {
				return {}, .Usage
			}
			if _, ok := ms.profile_parse(rest[i + 1]); !ok {
				return {}, .Usage
			}
			have_default = true
			default_name = rest[i + 1]
			i += 2
		case "--profile":
			if i + 3 >= len(rest) || out.profile_count >= ms.MAX_PROFILES {
				return {}, .Usage
			}
			id, ok := ms.profile_parse(rest[i + 1])
			if !ok || !path_arg_ok(rest[i + 2]) || !path_arg_ok(rest[i + 3]) {
				return {}, .Usage
			}
			for k in 0 ..< out.profile_count {
				if out.profiles[k].id == id {
					return {}, .Usage
				}
			}
			arg := Profile_Arg{id = id, executable = rest[i + 2], private_root = rest[i + 3]}
			used := 4
			spec, _ := ms.profile_spec(id)
			// The grant supplies the sole concrete model, immediately after
			// the triple. A model name never selects a profile. A fixed
			// profile may omit it except on a new run, because a resume reads
			// the sealed model.
			granted := i + 4 < len(rest) && rest[i + 4] == "--grant-model"
			if !granted && (spec.explicit_model || out.op == .Run) {
				return {}, .Usage
			}
			if granted {
				if i + 5 >= len(rest) || !no_nul(rest[i + 5]) {
					return {}, .Usage
				}
				if _, mok := profile_model_resolve(id, rest[i + 5]); !mok {
					return {}, .Usage
				}
				arg.model = rest[i + 5]
				used = 6
			}
			out.profiles[out.profile_count] = arg
			out.profile_count += 1
			i += used
		case "--max-steps", "--deadline-ms":
			if out.op != .Run || i + 1 >= len(rest) {
				return {}, .Usage
			}
			if tok == "--max-steps" {
				n, ok := decimal_in(rest[i + 1], 1, u64(fr.MAX_BUDGET))
				if have_steps || !ok {
					return {}, .Usage
				}
				have_steps = true
				out.max_steps = u32(n)
			} else {
				n, ok := decimal_in(rest[i + 1], 1, fr.MAX_DEADLINE_MS)
				if have_deadline || !ok {
					return {}, .Usage
				}
				have_deadline = true
				out.deadline_ms = n
			}
			i += 2
		case:
			// Includes every legacy grant token and unknown options.
			return {}, .Usage
		}
	}
	if !have_auth || !have_workdir || !have_default || out.profile_count == 0 {
		return {}, .Usage
	}
	if out.op == .Run && !have_file && !out.has_snapshot {
		return {}, .Usage
	}
	ids: [ms.MAX_PROFILES]ms.Profile_ID
	for k in 0 ..< out.profile_count {
		ids[k] = out.profiles[k].id
	}
	def, _ := ms.profile_parse(default_name)
	cat, cok := ms.catalog_make(ids[:out.profile_count], def)
	if !cok {
		return {}, .Usage // default must be an explicit member
	}
	out.catalog = cat
	out.profile_mode = true
	return out, .Ok
}
