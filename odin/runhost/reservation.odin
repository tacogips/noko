package runhost

// Creation decision for one chosen run ID. The root entries h-IDHEX and
// IDHEX are the permanent reservation index. Either entry alone excludes the
// ID. Zero values refuse, so an observation that was never made cannot admit.

Name_State :: enum u8 {
	Unknown,
	Occupied,
	Absent, // only a direct ENOENT from one no-follow stat
}

Reservation_Authority :: enum u8 {
	Unverified,
	Verified, // verified root and live exclusive owner
}

// Permits one exclusive creation attempt. It grants nothing durable. The
// exclusive mkdir still decides between competitors.
reservation_permitted :: proc "contextless" (authority: Reservation_Authority, host_name, run_name: Name_State) -> bool {
	return authority == .Verified && host_name == .Absent && run_name == .Absent
}
