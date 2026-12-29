#+test
package flowplan

import "core:mem"
import "core:strings"
import "core:testing"

@(private)
MEDIA_BEGIN :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"ok"},{"id":"p","kind":"media","media":`
@(private)
MEDIA_TAIL :: `],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}}]}`
@(private)
MEDIA_END :: `}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"}` + MEDIA_TAIL

@(test)
media_operations_are_typed_and_opt_in :: proc(t: ^testing.T) {
	rows := [4]string{
		`{"op":"video-frames","options":{}}`,
		`{"op":"audio-segments","attachmentIndex":0}`,
		`{"op":"speech-to-text","attachmentIndex":0}`,
		`{"op":"text-to-speech","text":"synthetic text"}`,
	}
	for raw, i in rows {
		source, err := strings.concatenate({MEDIA_BEGIN, raw, MEDIA_END}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		bytes := transmute([]u8)source
		plan, d := compile(bytes, nil, context.allocator)
		defer release(&plan)
		if !testing.expect(t, d.code == .None && plan != nil) {continue}
		mem.zero_slice(bytes)
		testing.expect_value(t, admit(&plan, {roles = {.Compute}}).code, Code.Denied)
		testing.expect_value(t, admit(&plan, {roles = {.Compute}, kinds = {.Media}}).code, Code.None)
		sum, ok := summary(&plan)
		testing.expect(t, ok && sum.plugins == 0 && sum.natives == 0)
		view, known := media(&plan, 1)
		testing.expect_value(t, known, true)
		testing.expect_value(t, view.op, Media_Op(i + 1))
		_, literal_media := media(&plan, 0)
		testing.expect_value(t, literal_media, false)
		#partial switch view.op {
		case .Video_Frames: testing.expect_value(t, view.video, Video_Options{10, 0.15, 960})
		case .Audio_Segments: testing.expect_value(t, view.audio, Audio_Options{180, -35, 0.4})
		case .Text_To_Speech: testing.expect_value(t, view.text, "synthetic text")
		}
	}
}

@(test)
media_schema_rejects_unowned_or_unbounded_operands :: proc(t: ^testing.T) {
	for raw in ([16]string{
		`{"op":"video-frames"}`,
		`{"op":"video-frames","options":{"timeoutMs":0}}`,
		`{"op":"video-frames","options":{"intervalSeconds":1e900}}`,
		`{"op":"video-frames","options":{"width":7681}}`,
		`{"op":"video-frames","options":{"width":2,"width":3}}`,
		`{"op":"video-frames","options":{},"attachmentIndex":0}`,
		`{"op":"video-frames","options":{"dedupeThreshold":-0.1}}`,
		`{"op":"audio-segments","silenceMinSeconds":0.049}`,
		`{"op":"audio-segments","timeoutMs":"30"}`,
		`{"op":"speech-to-text","attachmentIndex":16}`,
		`{"op":"speech-to-text","attachmentIndex":-1}`,
		`{"op":"speech-to-text","attachmentIndex":1.25}`,
		`{"op":"speech-to-text","path":"input"}`,
		`{"op":"text-to-speech","text":""}`,
		`{"op":"text-to-speech","text":"hello","model":"custom"}`,
		`{"op":"text-to-speech","text":"hello","provider":"../other"}`,
	}) {
		source, err := strings.concatenate({MEDIA_BEGIN, raw, MEDIA_END}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		testing.expectf(t, d.code != .None && plan == nil, "unexpected success for %s", raw)
	}
}

@(test)
media_graph_requires_direct_audio_producer :: proc(t: ^testing.T) {
	begin := MEDIA_BEGIN + `{"op":"text-to-speech","text":"hello"}},{"id":"a","kind":"media","media":{"op":"speech-to-text",`
	end := `}}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}},{"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`
	for selected, i in ([3]string{`"fromNode":"p"`, `"fromNode":"s"`, `"fromNode":"p","attachmentIndex":1`}) {
		source, err := strings.concatenate({begin, selected, end}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		if i != 0 {
			testing.expect(t, d.code == .Unsupported && plan == nil)
			continue
		}
		view, ok := media(&plan, 2)
		testing.expect(t, d.code == .None && ok && view.from_product && view.producer == 1)
	}
}

@(test)
media_compile_allocation_failures_are_atomic :: proc(t: ^testing.T) {
	source := MEDIA_BEGIN + `{"op":"text-to-speech","text":"hello","provider":"voice-profile"}` + MEDIA_END
	audit: Compile_Allocation_Audit
	a := mem.Allocator{procedure = compile_audit_allocator, data = &audit}
	plan, d := compile(transmute([]u8)source, nil, a)
	testing.expect(t, plan != nil && d.code == .None)
	release(&plan)
	testing.expect_value(t, audit.live, 0)
	for failure in 1..=audit.attempts {
		control := Compile_Allocation_Audit{fail_at = failure}
		check := mem.Allocator{procedure = compile_audit_allocator, data = &control}
		failed, reason := compile(transmute([]u8)source, nil, check)
		testing.expect(t, failed == nil && reason.code == .Out_Of_Memory)
		release(&failed)
		testing.expect_value(t, control.live, 0)
	}
}
