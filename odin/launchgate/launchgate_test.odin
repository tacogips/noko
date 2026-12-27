#+test
package launchgate

import "core:testing"

all_facts :: Facts{intent = true, owner = true, unused = true, live = true}

ready :: proc() -> Gate {
	g: Gate
	lg_init(&g)
	_ = lg_prepare(&g, true)
	_ = lg_publish(&g, true)
	_ = lg_begin(&g)
	_ = lg_identify(&g, true)
	_ = lg_admit(&g, true)
	return g
}

@(test)
success_commits_once_and_starts_once :: proc(t: ^testing.T) {
	g := ready()
	testing.expect(t, lg_invariant(&g))
	testing.expect(t, lg_commit(&g, all_facts))
	testing.expect_value(t, g.rights, 0)
	testing.expect(t, !lg_commit(&g, all_facts), "reused right")
	testing.expect(t, lg_create(&g))
	testing.expect(t, !lg_create(&g), "second start")
	testing.expect(t, !lg_invalidate(&g), "late invalidation")
	testing.expect_value(t, g.starts, 1)
	testing.expect(t, !lg_settle(&g), "borrowed settle")
	testing.expect(t, lg_finish(&g))
	testing.expect(t, lg_settle(&g))
	testing.expect(t, lg_release(&g))
	testing.expect(t, !lg_release(&g))
	testing.expect(t, lg_invariant(&g))
}

@(test)
each_failed_fact_invalidates_forever :: proc(t: ^testing.T) {
	for i in 0 ..< 4 {
		g := ready()
		f := all_facts
		switch i {
		case 0: f.intent = false
		case 1: f.owner = false
		case 2: f.unused = false
		case 3: f.live = false
		}
		testing.expect(t, !lg_commit(&g, f))
		testing.expect_value(t, g.phase, Phase.Invalidated)
		testing.expect(t, !lg_commit(&g, all_facts), "commit after invalidation")
		testing.expect(t, !lg_create(&g))
		testing.expect_value(t, g.starts, 0)
		testing.expect(t, lg_invariant(&g))
	}
	all_catalog := Catalog_Facts{true, true, true, true, true, true, true, true, true}
	for i in 0 ..< 9 {
		g := ready()
		f := all_catalog
		switch i {
		case 0: f.read = false
		case 1: f.source = false
		case 2: f.launch = false
		case 3: f.owner_pair = false
		case 4: f.current_key = false
		case 5: f.active = false
		case 6: f.revision = false
		case 7: f.instance = false
		case 8: f.request = false
		}
		testing.expect(t, !lg_catalog_commit(&g, all_facts, f))
		testing.expect_value(t, g.phase, Phase.Invalidated)
		testing.expect(t, !lg_catalog_commit(&g, all_facts, all_catalog))
		testing.expect(t, !lg_create(&g))
		testing.expect(t, lg_invariant(&g))
	}
	g := ready()
	testing.expect(t, lg_catalog_commit(&g, all_facts, all_catalog))
	testing.expect(t, lg_create(&g))
	testing.expect(t, !lg_create(&g))
	testing.expect(t, lg_invariant(&g))
}

@(test)
commit_needs_publication_and_authenticated_borrow :: proc(t: ^testing.T) {
	g: Gate
	lg_init(&g)
	testing.expect(t, !lg_commit(&g, all_facts))
	_ = lg_prepare(&g, true)
	testing.expect(t, !lg_commit(&g, all_facts), "unpublished")
	_ = lg_publish(&g, true)
	testing.expect(t, !lg_commit(&g, all_facts), "no borrow")
	_ = lg_begin(&g)
	testing.expect(t, !lg_commit(&g, all_facts), "unauthenticated")
	testing.expect(t, !lg_identify(&g, false))
	_ = lg_identify(&g, true)
	testing.expect(t, !lg_commit(&g, all_facts), "unadmitted")
	testing.expect_value(t, g.phase, Phase.Published)
	testing.expect(t, !lg_begin(&g), "second attempt")
}

@(test)
stop_orders :: proc(t: ^testing.T) {
	g := ready()
	testing.expect(t, lg_stop(&g))
	testing.expect_value(t, g.phase, Phase.Invalidated)
	testing.expect(t, !lg_commit(&g, all_facts))
	g = ready()
	testing.expect(t, lg_commit(&g, all_facts))
	testing.expect(t, lg_stop(&g))
	testing.expect_value(t, g.phase, Phase.Committed)
	testing.expect(t, lg_create(&g), "a committed right survives a late stop")
	testing.expect(t, lg_invariant(&g))
}

@(test)
two_contenders_have_one_start :: proc(t: ^testing.T) {
	g := ready()
	testing.expect(t, lg_commit(&g, all_facts))
	testing.expect(t, lg_rival(&g))
	testing.expect(t, !lg_create(&g), "lost claim")
	testing.expect_value(t, g.starts, 0)
	testing.expect_value(t, g.rival_starts, 1)
	testing.expect_value(t, g.phase, Phase.Settled)
	testing.expect(t, lg_invariant(&g))
	h := ready()
	testing.expect(t, lg_rival(&h))
	testing.expect(t, !lg_commit(&h, all_facts), "claimed id")
	testing.expect(t, !lg_rival(&h))
}

@(test)
failed_publication_and_hard_exit :: proc(t: ^testing.T) {
	g: Gate
	lg_init(&g)
	_ = lg_prepare(&g, true)
	testing.expect(t, lg_publish(&g, false))
	testing.expect_value(t, g.rights, 0)
	testing.expect(t, !lg_begin(&g))
	h := ready()
	testing.expect(t, lg_hard_exit(&h))
	testing.expect_value(t, h.rights, 0)
	testing.expect(t, !h.borrow)
	testing.expect(t, !lg_commit(&h, all_facts))
	testing.expect(t, !lg_release(&h))
	testing.expect(t, lg_invariant(&h))
}

// Exhaustive over every action sequence of length 6 drawn from 14 actions.
@(test)
every_reachable_state_keeps_the_invariant :: proc(t: ^testing.T) {
	count := 0
	seq: [6]int
	for {
		g: Gate
		lg_init(&g)
		for a in seq {
			switch a {
			case 0:  _ = lg_prepare(&g, true)
			case 1:  _ = lg_prepare(&g, false)
			case 2:  _ = lg_publish(&g, true)
			case 3:  _ = lg_begin(&g)
			case 4:  _ = lg_identify(&g, true)
			case 5:  _ = lg_admit(&g, true)
			case 6:  _ = lg_commit(&g, all_facts)
			case 7:  _ = lg_commit(&g, Facts{intent = false, owner = true, unused = true, live = true})
			case 8:  _ = lg_create(&g)
			case 9:  _ = lg_rival(&g)
			case 10: _ = lg_stop(&g)
			case 11: _ = lg_finish(&g)
			case 12: _ = lg_settle(&g)
			case 13: _ = lg_release(&g)
			}
			if !lg_invariant(&g) {
				testing.expectf(t, false, "invariant broken after %v", seq)
				return
			}
		}
		count += 1
		i := 0
		for i < len(seq) {
			seq[i] += 1
			if seq[i] < 14 { break }
			seq[i] = 0
			i += 1
		}
		if i == len(seq) { break }
	}
	testing.expect_value(t, count, 7529536)
}
