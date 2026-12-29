#+test
package speechstep

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import secret "../connectors/secret"
import transport "../connectors/transport"
import http "../../vendor/odin-http-client/odin/http"

@(test)
requests_are_bounded_and_carry_only_selected_bytes :: proc(t: ^testing.T) {
	model_text: [32]u8
	configured := fmt.bprintf(model_text[:], "%d", MAX_TEXT)
	audio := transmute([]u8)string("selected audio")
	body, built := transcribe_body(configured, .Wav, audio, context.allocator)
	defer release(&body)
	testing.expect(t, built && strings.has_prefix(content_type(&body), "multipart/form-data; boundary="))
	testing.expect(t, strings.contains(string(body.bytes), "\r\nselected audio\r\n"))
	testing.expect(t, !strings.contains(string(body.bytes), "other audio"))
	wrong, accepted := transcribe_body("x\r\nInvalid: y", .Wav, audio, context.allocator)
	defer release(&wrong)
	testing.expect(t, !accepted && wrong.bytes == nil)
	synth, valid := synthesize_body(configured, "voice", "line \"quoted\"", context.allocator)
	defer release(&synth)
	testing.expect(t, valid && content_type(&synth) == "application/json")
	testing.expect(t, strings.contains(string(synth.bytes), `"input":"line \"quoted\""`))
	testing.expect(t, strings.contains(string(synth.bytes), `"response_format":"wav"`))
}

@(private)
Speech_Test :: struct {
	test: ^testing.T,
	calls: int,
	stop: bool,
	fields: [1]http.Field,
	body: string,
}

@(private)
test_exchange :: proc(ctx: rawptr, _: ^transport.Client, req: transport.Request) -> (transport.Response, transport.Failure) {
	f := (^Speech_Test)(ctx)
	f.calls += 1
	testing.expect(f.test, req.url == PROVIDER_ORIGIN + TRANSCRIBE_PATH && req.limits.attempts == 1 && req.limits.redirects == 0)
	if f.stop {transport.cancel(req.cancel)}
	return {status = 200, body = transmute([]u8)f.body, inner = {head = {status = 200, fields = f.fields[:]}}}, {}
}

@(test)
transcription_checks_status_type_result_caps_and_cancellation :: proc(t: ^testing.T) {
	dst: [256]u8
	token, has_token := secret.make_secret("offline-test-token")
	if !testing.expect(t, has_token) {return}
	defer secret.destroy(&token)
	model_text: [32]u8
	profile := Profile{direction = .Transcribe, model = fmt.bprintf(model_text[:], "%d", MAX_TEXT),
	                   max_input = 10, max_output = 25, timeout = 10 * time.Second}
	for i in 0 ..< 6 {
		cancel: transport.Cancel
		f := Speech_Test{test = t, fields = {{"Content-Type", "application/json"}}, body = `{"text":"sample"}`}
		deadline := time.tick_add(time.tick_now(), time.Second)
		want := Result.Ok
		switch i {
		case 1: f.body = `{"text":"012345678901234567890123456789"}`; want = .Failed
		case 2: f.fields[0].value = "text/html"; want = .Failed
		case 3: f.body = `{"text":""}`; want = .Failed
		case 4: transport.cancel(&cancel); want = .Stopped
		case 5: f.stop = true; want = .Stopped
		}
		rights := Authority{live = proc(_: rawptr) -> bool {return true}, deadline = deadline, cancel = &cancel}
		n, wave, result := dispatch(profile, .Wav, transmute([]u8)string("audio"), "", token,
		                            rights, dst[:], context.allocator, test_exchange, &f)
		testing.expect_value(t, result, want)
		testing.expect_value(t, f.calls, 0 if i == 4 else 1)
		testing.expect(t, wave == nil)
		if want == .Ok {testing.expect_value(t, string(dst[:n]), `{"text":"sample"}`)}
	}
}

@(test)
synthesis_rejects_truncated_pcm :: proc(t: ^testing.T) {
	wave := transmute([]u8)string("RIFF\x26\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x02\x00\x00\x00\x00\x00")
	testing.expect(t, valid_wave(wave))
	for i in 0 ..< len(wave) {
		testing.expect(t, !valid_wave(wave[:i]))
	}
}
