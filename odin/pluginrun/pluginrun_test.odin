#+test
package pluginrun

import "core:testing"
import "../sandbox"

@(test)
verdict_is_the_whole_table :: proc(t: ^testing.T) {
	// The table of section 8, written again as rows. Every input is visited.
	kinds := [?]End_Kind{.Refused, .Exited, .Signalled, .Timed_Out, .Output_Limit, .Cancelled, .Not_Stopped}
	for bits in 0 ..< 128 {
		for kind in kinds {
			s := Seen {
				launched = bits & 1 != 0, sent = bits & 2 != 0, started = bits & 4 != 0, ended = bits & 8 != 0,
				eof = bits & 16 != 0, reaped = bits & 32 != 0, stop_asked = bits & 64 != 0, end = {kind = kind},
			}
			want := Status.Lost
			switch {
			case !s.launched || !s.sent:
				want = .Cancelled if s.stop_asked else .Not_Started
			case !s.reaped:
				want = .Lost
			case s.ended && kind == .Refused:
				want = .Refused
			case s.ended && kind == .Not_Stopped:
				want = .Lost
			case s.ended && kind == .Cancelled:
				want = .Cancelled if s.stop_asked else .Lost
			case s.ended:
				want = .Ended if s.started else .Lost
			case s.eof && !s.started:
				want = .Cancelled if s.stop_asked else .Not_Started
			}
			testing.expectf(t, verdict(s) == want, "bits %d kind %v: %v, want %v", bits, kind, verdict(s), want)
		}
	}
	// A start followed by silence is never a proof that nothing ran.
	testing.expect_value(t, verdict({launched = true, sent = true, reaped = true, eof = true, started = true}), Status.Lost)
}

@(test)
the_guard_end_is_the_whole_table :: proc(t: ^testing.T) {
	outcomes := [?]sandbox.Outcome{.Not_Run, .Launch_Failed, .Exited, .Timed_Out, .Cancelled, .Not_Stopped}
	for outcome in outcomes {
		for over in ([2]bool{false, true}) {
			for lost in ([2]bool{false, true}) {
				for signal in ([2]int{0, 9}) {
					r: sandbox.Result
					r.outcome = outcome
					r.output_lost = lost
					r.signal = signal
					r.code = 3
					want: End
					#partial switch outcome {
					case .Not_Run, .Launch_Failed: want = {kind = .Refused}
					case .Timed_Out: want = {kind = .Timed_Out}
					case .Cancelled: want = {kind = .Output_Limit if over else .Cancelled}
					case .Not_Stopped: want = {kind = .Not_Stopped}
					case .Exited:
						switch {
						case over || lost: want = {kind = .Output_Limit}
						case signal != 0: want = {kind = .Signalled, code = 9}
						case: want = {kind = .Exited, code = 3}
						}
					}
					got := guard_end(r, over)
					testing.expectf(t, got == want, "%v over=%v lost=%v signal=%d: %v", outcome, over, lost, signal, got)
				}
			}
		}
	}
}

// One stream of H, G and E pushed in chunks of the given size.
@(private = "file")
read_stream :: proc(t: ^testing.T, stream: []u8, chunk: int) -> (tags: [3]u8, count: int) {
	room: [64]u8
	reader := Reader{body = room[:]}
	at := 0
	for at < len(stream) {
		end := min(at + chunk, len(stream))
		for at < end {
			used, tag, body, status := reader_push(&reader, stream[at:end])
			at += used
			if !testing.expect(t, status != .Bad && used > 0) {return}
			if status != .Ready {continue}
			if !testing.expect(t, count < len(tags)) {return}
			tags[count] = tag
			count += 1
			switch tag {
			case 'H': testing.expect(t, string(body) == HELLO)
			case 'G': testing.expect(t, len(body) == 0)
			case 'E':
				end_of, output, ok := decode_end(body)
				testing.expect(t, ok && end_of == (End{kind = .Signalled, code = 258}) && string(output) == "out")
			}
		}
	}
	return
}

@(test)
messages_survive_every_split_and_refuse_bad_lengths :: proc(t: ^testing.T) {
	stream: [64]u8
	n := 0
	head: [MESSAGE_HEAD]u8
	message_head(&head, 'H', len(HELLO))
	n += copy(stream[n:], head[:])
	n += copy(stream[n:], HELLO)
	message_head(&head, 'G', 0)
	n += copy(stream[n:], head[:])
	message_head(&head, 'E', END_HEAD + 3)
	n += copy(stream[n:], head[:])
	// kind 2, code 0x102, little endian, then the output.
	n += copy(stream[n:], []u8{2, 2, 1, 0, 0, 'o', 'u', 't'})
	for chunk in 1 ..= n {
		tags, count := read_stream(t, stream[:n], chunk)
		testing.expectf(t, count == 3 && tags == [3]u8{'H', 'G', 'E'}, "chunk %d", chunk)
	}

	Bad :: struct {tag: u8, size: u32}
	bad := [?]Bad {
		{'H', u32(len(HELLO) - 1)}, {'H', u32(len(HELLO) + 1)}, {'G', 1}, {'E', END_HEAD - 1},
		{'E', 65}, {'E', max(u32)}, {'X', 0},
	}
	for b in bad {
		room: [64]u8
		reader := Reader{body = room[:]}
		message_head(&head, b.tag, 0)
		store_u32(head[1:], b.size)
		_, _, _, status := reader_push(&reader, head[:])
		testing.expectf(t, status == .Bad, "%c %d", rune(b.tag), b.size)
	}
	_, _, ok := decode_end([]u8{7, 0, 0, 0, 0})
	testing.expect(t, !ok)
	_, _, ok = decode_end([]u8{1, 0, 0, 0})
	testing.expect(t, !ok)
}

@(test)
a_request_is_read_back_exactly_or_not_at_all :: proc(t: ^testing.T) {
	args := [?]string{"a", ""}
	writes := [?]string{"/w"}
	env := [?]Env_Entry{{"K", "v"}}
	input := [?]u8{'{', '}'}
	r := Request {
		home = "/h", program = "/p", args = args[:], working_dir = "/d", writes = writes[:], env = env[:],
		input = input[:], timeout_ms = MAX_TIMEOUT_MS,
	}
	r.digest[0], r.digest[31] = 1, 2
	bytes: [512]u8
	n, ok := encode_request(bytes[:], r)
	size, sized := request_size(r)
	if !testing.expect(t, ok && sized && n == size) {return}
	lists := new(Decoded_Lists)
	defer free(lists)
	got, decoded := decode_request(bytes[:n], lists)
	testing.expect(t, decoded && got.home == "/h" && got.program == "/p" && got.digest == r.digest &&
		len(got.args) == 2 && got.args[0] == "a" && got.args[1] == "" && got.working_dir == "/d" &&
		len(got.writes) == 1 && got.writes[0] == "/w" && len(got.env) == 1 && got.env[0] == env[0] &&
		string(got.input) == "{}" && got.timeout_ms == MAX_TIMEOUT_MS)
	for cut in 0 ..< n {
		_, short := decode_request(bytes[:cut], lists)
		testing.expectf(t, !short, "accepted %d of %d bytes", cut, n)
	}
	_, long := decode_request(bytes[:n + 1], lists)
	testing.expect(t, !long)

	invalid: [5]Request
	for &bad in invalid {bad = r}
	invalid[0].timeout_ms = 0
	invalid[1].timeout_ms = MAX_TIMEOUT_MS + 1
	invalid[2].program = "relative"
	invalid[3].env = []Env_Entry{{"A=B", "v"}}
	invalid[4].args = []string{"a\x00"}
	for bad, i in invalid {
		_, accepted := request_size(bad)
		testing.expectf(t, !accepted, "row %d accepted", i)
	}
}
