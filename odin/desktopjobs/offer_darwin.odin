#+build darwin
package desktopjobs

import "core:sync"
import app "../appmodel"
import as "../appservice"

// The review itself is Source-owned and carries all effective access rows,
// inputs and routes. Settings holds this redacted entry point into that review.
Offer_View :: struct {
	serial: u64,
	key: app.Desktop_Key,
	mode: app.Desktop_Mode,
	source: string, // static name of the Source owning the exact review
	target: app.Desktop_Text,
	max_steps: u32,
	deadline_ms: u64,
	full_access: bool,
}

Offer :: struct {
	view: Offer_View,
	user: rawptr,
	// The Source displays the exact review and consumes affirmative consent,
	// then performs its checked admission with this new hub ticket.
	start: proc(user: rawptr, ticket: u64, key: app.Desktop_Key, stop: ^as.Signal) -> app.Desktop_Outcome,
}

// Called by the hub Source that owns the preview. Its callback storage lives
// until hub shutdown or removal of the offer by that same hub worker.
offer_publish :: proc(j: ^Jobs, candidate: Offer) -> (serial: u64, ok: bool) {
	if j == nil || candidate.start == nil || candidate.view.mode == .None ||
	   !as.desktop_stamp_valid(candidate.view.key.stamp) ||
	   candidate.view.key.section_generation == 0 || candidate.view.target.n == 0 ||
	   candidate.view.key.stamp != j.authority.observe(j.authority.user) {return 0, false}
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	if !j.ready || j.draining || !managed_live(j) || j.offer_serial >= (u64(1)<<56)-1 {return 0, false}
	j.offer_serial += 1
	j.offer = candidate
	j.offer.view.serial = j.offer_serial
	return j.offer_serial, true
}

offer_snapshot :: proc(j: ^Jobs, stamp: app.Desktop_Stamp) -> Offer_View {
	if j == nil {return {}}
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	if j.draining || !managed_live(j) || j.offer.view.key.stamp != stamp {return {}}
	return j.offer.view
}

// Both Run and Start consume the exact offer before prompting. Run can also
// use this to invalidate its own offered copy before doing its normal review.
offer_take :: proc(j: ^Jobs, serial: u64, key: app.Desktop_Key) -> (Offer, bool) {
	if j == nil || serial == 0 || j.authority.observe(j.authority.user) != key.stamp {return {}, false}
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	if j.draining || j.offer.view.serial != serial || j.offer.view.key != key {return {}, false}
	offer := j.offer
	j.offer = {}
	if !managed_live(j) {return {}, false}
	return offer, true
}

// A profile switch, preview edit or closed prompt invalidates only the
// corresponding offer. A stale close cannot erase a newer review.
offer_invalidate :: proc(j: ^Jobs, serial: u64, key: app.Desktop_Key) {
	if j == nil || serial == 0 {return}
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	if j.offer.view.serial == serial && j.offer.view.key == key {j.offer = {}}
}
