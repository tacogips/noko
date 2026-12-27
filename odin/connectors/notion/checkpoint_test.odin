#+test
package connector_notion

import "core:testing"

@(private)
CHECKPOINT_TEST_INPUT :: `{"requestId":"0123456789abcdef0123456789abcdef","pageId":"00000000-0000-4000-9000-000000000011","children":[{"paragraph":{"rich_text":[{"text":{"content":"one","link":{"url":"https://example.invalid/a"}},"annotations":{"bold":true}}]}}]}`

@(private)
CHECKPOINT_TEST_RECEIPT :: `{"object":"list","has_more":false,"next_cursor":null,"results":[{"object":"block","type":"paragraph","has_children":false,"id":"00000000-0000-4000-9000-000000000012","paragraph":{"rich_text":[{"type":"text","text":{"content":"one","link":{"url":"https://example.invalid/a"}},"annotations":{"bold":true}}]}}]}`

@(private)
checkpoint_dispose_test :: proc(c: ^Checkpoint) {
	delete(c.bound)
	delete(c.rows)
	delete(c.bodies)
}

@(private)
checkpoint_allocation_failures :: proc(t: ^testing.T) {
	op, _ := write_find("publishPage")
	backing := context.allocator
	finished := false
	for n in 0 ..< 500 {
		countdown := Countdown{backing = backing, remaining = n}
		p: Write_Plan
		f := write_open(&p, op, CHECKPOINT_TEST_INPUT, {countdown_proc, &countdown})
		defer write_close(&p)
		testing.expect_value(t, f.status, countdown.refused ? Status.Memory : Status.Ok)
		if !countdown.refused {finished = true; break}
	}
	testing.expect(t, finished, "checkpoint input completed its allocation sweep")

	p: Write_Plan
	defer write_close(&p)
	if !testing.expect_value(t, write_open(&p, op, CHECKPOINT_TEST_INPUT).status, Status.Ok) {return}
	reference: Checkpoint
	defer checkpoint_dispose_test(&reference)
	if !testing.expect_value(t, checkpoint_prepare(&reference, &p).status, Status.Ok) {return}
	finished = false
	for n in 0 ..< 500 {
		countdown := Countdown{backing = backing, remaining = n}
		context.allocator = {countdown_proc, &countdown}
		c: Checkpoint
		defer checkpoint_dispose_test(&c)
		f := checkpoint_prepare(&c, &p)
		// The dynamic arena can refuse to keep a block for reuse during
		// cleanup. It frees that block directly, preserving a valid result.
		if f.status == .Ok {
			testing.expect_value(t, c.plan, reference.plan)
			testing.expect_value(t, c.cuts[0], reference.cuts[0])
			testing.expect_value(t, c.bodies[0], reference.bodies[0])
		} else {
			testing.expect(t, countdown.refused)
			testing.expect_value(t, f.status, Status.Memory)
		}
		if !countdown.refused {finished = f.status == .Ok; break}
	}
	testing.expect(t, finished, "checkpoint plan completed its allocation sweep")

	finished = false
	for n in 0 ..< 500 {
		c: Checkpoint
		defer checkpoint_dispose_test(&c)
		if !testing.expect_value(t, checkpoint_prepare(&c, &p).status, Status.Ok) {return}
		countdown := Countdown{backing = backing, remaining = n}
		{
			context.allocator = {countdown_proc, &countdown}
			st := checkpoint_receipt(&c, transmute([]u8)string(CHECKPOINT_TEST_RECEIPT), 0, 1)
			if st == .Ok {
				testing.expect_value(t, c.receipts, 1)
				testing.expect_value(t, c.rows[0].id, checkpoint_uuid("00000000-0000-4000-9000-000000000012"))
				testing.expect_value(t, c.rows[0].body, reference.bodies[0])
			} else {
				testing.expect(t, countdown.refused)
				testing.expect_value(t, st, Status.Memory)
				testing.expect_value(t, c.receipts, 0)
			}
			if !countdown.refused {finished = st == .Ok; break}
		}
	}
	testing.expect(t, finished, "post-send receipt completed its allocation sweep")
}
