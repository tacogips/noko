#+build darwin
package providertransport

// TEST-ONLY. Staged by check.py into a disposable copy of this package. S1 of
// adapter-design.md replaces the body of native_resolve with a call of
// harness_native_resolve. Everything after the scripted event is production:
// check, classify_delivery (which validates and stages the records exactly like
// the native callback does), resolver_finish and the session's answer_select.
// No getaddrinfo, mach port, message receive or cancel call is made. A family's
// `live` flag is raised only immediately before classify_delivery, so
// resolver_cancel never reaches gai_cancel for a family that had no delivery.

HARNESS_MAX_EVENTS :: 4
HARNESS_MAX_RECORDS :: 4
HARNESS_QUERY_MAX :: 128

// One scripted delivery of the resolver: the query it answers, the family it
// belongs to (0 is A, 1 is AAAA), a status and the records it carries.
Harness_Event :: struct {
	query:  [HARNESS_QUERY_MAX]u8,
	qlen:   int,
	family: int,
	status: i32,
	n:      int,
	addrs:  [HARNESS_MAX_RECORDS]Addr,
}

harness_events: [HARNESS_MAX_EVENTS]Harness_Event
harness_event_count: int
harness_event_next: int

// Appends one event. False when full or malformed. Called by the host before
// pt.open, never by the dial.
harness_script_add :: proc(query: string, family: int, addrs: []Addr) -> bool {
	if harness_event_count >= HARNESS_MAX_EVENTS || family < 0 || family > 1 { return false }
	if len(query) == 0 || len(query) > HARNESS_QUERY_MAX || len(addrs) == 0 || len(addrs) > HARNESS_MAX_RECORDS { return false }
	ev := &harness_events[harness_event_count]
	ev^ = {}
	copy(ev.query[:], query)
	ev.qlen = len(query)
	ev.family = family
	ev.n = len(addrs)
	for a, i in addrs {
		want: Family = .V4 if family == 0 else .V6
		if a.family != want { return false }
		ev.addrs[i] = a
	}
	harness_event_count += 1
	harness_tel.events_total = harness_event_count
	return true
}

// The next event, which must be of the family being resolved.
@(private)
harness_script_next :: proc(family: int) -> (ev: ^Harness_Event, ok: bool) {
	if harness_event_next >= harness_event_count { return nil, false }
	e := &harness_events[harness_event_next]
	if e.family != family { return nil, false }
	harness_event_next += 1
	harness_tel.events_consumed += 1
	return e, true
}

@(private)
harness_native_resolve :: proc(st: ^State, host: string) -> (n: int, op: Op) {
	r := &st.native.res
	tel := &harness_tel
	tel.resolve_calls += 1
	node: [128]u8
	if len(host) == 0 || len(host) > 100 { return 0, .Failed }
	copy(node[:], host)
	node[len(host)] = '.'
	query := string(node[:len(host) + 1])

	sa4: [HARNESS_MAX_RECORDS]Sockaddr_In
	sa6: [HARNESS_MAX_RECORDS]Sockaddr_In6
	ais: [HARNESS_MAX_RECORDS]Addrinfo
	for i in 0 ..< 2 {
		if op = check(st); op != .Ok {
			resolver_cancel(st)
			return 0, op
		}
		r.ctx[i] = Resolver_Ctx{st = st, idx = i}
		r.fam[i] = .Pending
		ev, ok := harness_script_next(i)
		if !ok {
			tel.resolve_refused = true
			resolver_cancel(st)
			return 0, .Failed
		}
		if string(ev.query[:ev.qlen]) != query {
			tel.query_mismatch = true
			resolver_cancel(st)
			return 0, .Failed
		}
		for k in 0 ..< ev.n {
			ais[k] = Addrinfo{socktype = SOCK_STREAM}
			if i == 0 {
				sa4[k] = Sockaddr_In{len = size_of(Sockaddr_In), family = AF_INET}
				for j in 0 ..< 4 {
					sa4[k].addr[j] = ev.addrs[k].b[j]
				}
				ais[k].family = AF_INET
				ais[k].addrlen = size_of(Sockaddr_In)
				ais[k].addr = &sa4[k]
			} else {
				sa6[k] = Sockaddr_In6{len = size_of(Sockaddr_In6), family = AF_INET6}
				for j in 0 ..< 16 {
					sa6[k].addr[j] = ev.addrs[k].b[j]
				}
				ais[k].family = AF_INET6
				ais[k].addrlen = size_of(Sockaddr_In6)
				ais[k].addr = &sa6[k]
			}
			if k + 1 < ev.n { ais[k].next = &ais[k + 1] }
		}
		tel.records_delivered += ev.n
		r.live[i] = true // only now, immediately before the delivery consumes it
		classify_delivery(r, i, ev.status, &ais[0])
	}
	return resolver_finish(st)
}
