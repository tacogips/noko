#+build darwin
package handoff

import "core:fmt"

@(private)
compare_binding :: proc(s: Site, name: string, want, got: Binding) -> bool {
	if !same(s, fmt.tprintf("%s.session", name), want.session, got.session) {return false}
	if !same(s, fmt.tprintf("%s.plan", name), want.plan, got.plan) {return false}
	if !same(s, fmt.tprintf("%s.instance", name), want.instance, got.instance) {return false}
	if !same(s, fmt.tprintf("%s.grant", name), want.grant, got.grant) {return false}
	if !same(s, fmt.tprintf("%s.stamp", name), want.stamp, got.stamp) {return false}
	if !same(s, fmt.tprintf("%s.access", name), want.access, got.access) {return false}
	if !same(s, fmt.tprintf("%s.bytes", name), want.bytes, got.bytes) {return false}
	if !same(s, fmt.tprintf("%s.route", name), want.route, got.route) {return false}
	if !same(s, fmt.tprintf("%s.level", name), want.level, got.level) {return false}
	if !same(s, fmt.tprintf("%s.consent", name), want.consent, got.consent) {return false}
	return true
}

@(private)
compare_projection :: proc(s: Site, name: string, want, got: Projection) -> bool {
	if !same(s, fmt.tprintf("%s.phase", name), want.phase, got.phase) {return false}
	if !same(s, fmt.tprintf("%s.child", name), want.child, got.child) {return false}
	if !same(s, fmt.tprintf("%s.disk", name), want.disk, got.disk) {return false}
	if !same(s, fmt.tprintf("%s.durable", name), want.durable, got.durable) {return false}
	if !same(s, fmt.tprintf("%s.pending", name), want.pending, got.pending) {return false}
	if !same(s, fmt.tprintf("%s.ack", name), want.ack, got.ack) {return false}
	if !same(s, fmt.tprintf("%s.visible", name), want.visible, got.visible) {return false}
	if !same(s, fmt.tprintf("%s.premature", name), want.premature, got.premature) {return false}
	if !same(s, fmt.tprintf("%s.committed", name), want.committed, got.committed) {return false}
	if !same(s, fmt.tprintf("%s.offer", name), want.offer, got.offer) {return false}
	if !same(s, fmt.tprintf("%s.serial", name), want.serial, got.serial) {return false}
	if !same(s, fmt.tprintf("%s.ticket", name), want.ticket, got.ticket) {return false}
	if !same(s, fmt.tprintf("%s.lastTicket", name), want.lastTicket, got.lastTicket) {return false}
	if !same(s, fmt.tprintf("%s.generation", name), want.generation, got.generation) {return false}
	if !same(s, fmt.tprintf("%s.nextSession", name), want.nextSession, got.nextSession) {return false}
	if !same(s, fmt.tprintf("%s.mode", name), want.mode, got.mode) {return false}
	if !same(s, fmt.tprintf("%s.frozen", name), want.frozen, got.frozen) {return false}
	if !same(s, fmt.tprintf("%s.actual", name), want.actual, got.actual) {return false}
	if !same(s, fmt.tprintf("%s.reviewed", name), want.reviewed, got.reviewed) {return false}
	if !same(s, fmt.tprintf("%s.owner", name), want.owner, got.owner) {return false}
	if !same(s, fmt.tprintf("%s.live", name), want.live, got.live) {return false}
	if !same(s, fmt.tprintf("%s.stop", name), want.stop, got.stop) {return false}
	if !same(s, fmt.tprintf("%s.exited", name), want.exited, got.exited) {return false}
	if !same(s, fmt.tprintf("%s.locked", name), want.locked, got.locked) {return false}
	if !same(s, fmt.tprintf("%s.uncertain", name), want.uncertain, got.uncertain) {return false}
	if !same(s, fmt.tprintf("%s.blocked", name), want.blocked, got.blocked) {return false}
	if !same(s, fmt.tprintf("%s.retryable", name), want.retryable, got.retryable) {return false}
	if !same(s, fmt.tprintf("%s.reaped", name), want.reaped, got.reaped) {return false}
	if !same(s, fmt.tprintf("%s.orphan", name), want.orphan, got.orphan) {return false}
	if !same(s, fmt.tprintf("%s.peer", name), want.peer, got.peer) {return false}
	if !same(s, fmt.tprintf("%s.reserved", name), want.reserved, got.reserved) {return false}
	if !same(s, fmt.tprintf("%s.abandoned", name), want.abandoned, got.abandoned) {return false}
	if !same(s, fmt.tprintf("%s.mkdir", name), want.mkdir, got.mkdir) {return false}
	if !same(s, fmt.tprintf("%s.started", name), want.started, got.started) {return false}
	if !same(s, fmt.tprintf("%s.issued", name), want.issued, got.issued) {return false}
	if !same(s, fmt.tprintf("%s.winner", name), want.winner, got.winner) {return false}
	if !same(s, fmt.tprintf("%s.loss", name), want.loss, got.loss) {return false}
	if !same(s, fmt.tprintf("%s.status", name), want.status, got.status) {return false}
	if !same(s, fmt.tprintf("%s.physical", name), want.physical, got.physical) {return false}
	if !same(s, fmt.tprintf("%s.takenSerial", name), want.takenSerial, got.takenSerial) {return false}
	if !same(s, fmt.tprintf("%s.takenKey", name), want.takenKey, got.takenKey) {return false}
	if !same(s, fmt.tprintf("%s.offerKey", name), want.offerKey, got.offerKey) {return false}
	if !same(s, fmt.tprintf("%s.hubCounter", name), want.hubCounter, got.hubCounter) {return false}
	if !same(s, fmt.tprintf("%s.keyHeld", name), want.keyHeld, got.keyHeld) {return false}
	if !same(s, fmt.tprintf("%s.sendCut", name), want.sendCut, got.sendCut) {return false}
	if !same(s, fmt.tprintf("%s.fileSynced", name), want.fileSynced, got.fileSynced) {return false}
	if !same(s, fmt.tprintf("%s.childFailure", name), want.childFailure, got.childFailure) {return false}
	if !same(s, fmt.tprintf("%s.childResult", name), want.childResult, got.childResult) {return false}
	if !same(s, fmt.tprintf("%s.pid", name), want.pid, got.pid) {return false}
	if !same(s, fmt.tprintf("%s.birth", name), want.birth, got.birth) {return false}
	if !same(s, fmt.tprintf("%s.waited", name), want.waited, got.waited) {return false}
	if !same(s, fmt.tprintf("%s.elapsed", name), want.elapsed, got.elapsed) {return false}
	if !same(s, fmt.tprintf("%s.termSent", name), want.termSent, got.termSent) {return false}
	if !same(s, fmt.tprintf("%s.killSent", name), want.killSent, got.killSent) {return false}
	return true
}

@(private)
compare_event :: proc(s: Site, name: string, want, got: Event) -> bool {
	if !same(s, fmt.tprintf("%s.op", name), want.op, got.op) {return false}
	if !same(s, fmt.tprintf("%s.arg", name), want.arg, got.arg) {return false}
	if !same(s, fmt.tprintf("%s.key", name), want.key, got.key) {return false}
	if !same(s, fmt.tprintf("%s.input", name), want.input, got.input) {return false}
	if !same(s, fmt.tprintf("%s.result", name), want.result, got.result) {return false}
	return true
}
