package localweb

// Refine an accepted admit decision for a mounted, public document. Pass the
// same raw method, target and parsed headers. The caller still has to finish
// framing the request within the admitted body cap before sending a reply.
select_document :: proc(gate: Gate, admitted: Admitted, method, target: string, headers: []Header, mounted: bool) -> bool {
	if !mounted || admitted.action != .Not_Found || method != "GET" || target != "/" {return false}
	host, has_host, host_ok := one(headers, "host")
	if !host_ok || !has_host || !names_port(host, "127.0.0.1:", gate.port) {return false}
	origin, has_origin, origin_ok := one(headers, "origin")
	if !origin_ok || (has_origin && !names_port(origin, "http://127.0.0.1:", gate.port)) {return false}

	mode, _, mode_ok := one(headers, "sec-fetch-mode")
	dest, _, dest_ok := one(headers, "sec-fetch-dest")
	site, _, site_ok := one(headers, "sec-fetch-site")
	return mode_ok && mode == "navigate" && dest_ok && dest == "document" &&
	       site_ok && (site == "none" || site == "same-origin")
}
