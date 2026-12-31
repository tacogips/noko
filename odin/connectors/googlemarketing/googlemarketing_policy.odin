package googlemarketing

import "core:strings"

import soc "../socialauth"
import spec "spec"

profile :: proc "contextless" (row: spec.Row) -> (soc.Profile, soc.Origin) {
	switch row.product {
	case .Ads:
		switch row.role {
		case .Reader: return .Ads_Reader, .Google_Ads
		case .Writer: return .Ads_Writer, .Google_Ads
		case .Deleter: return .Ads_Deleter, .Google_Ads
		case .Admin: return .Ads_Admin, .Google_Ads
		case .Invalid: return {}, {}
		}
	case .AdSense: return .AdSense_Reader, .AdSense
	case .AdMob: return (.AdMob_Writer if row.role == .Writer else .AdMob_Reader), .AdMob
	case .Analytics_Data: return .Analytics_Data_Reader, .Analytics_Data
	case .Search_Console: return .Search_Console_Reader, .Search_Console
	case .Invalid: return {}, {}
	}
	return {}, {}
}

catalog :: proc(profile_id: soc.Profile, origin_id: soc.Origin, right: soc.Right) -> bool {
	row := spec.get(spec.ID(right.id))
	expected, origin := profile(row)
	return row.id != .Invalid && right.name == row.name &&
		profile_id == expected && origin_id == origin
}

scopes_allow :: proc(profile_id: soc.Profile, origin_id: soc.Origin, kind: soc.Credential_Kind,
                     right: soc.Right, scopes: string) -> bool {
	return kind == .Bearer && catalog(profile_id, origin_id, right) && scopes == soc.profile_info(profile_id).scopes
}

// Normalize the historical product and no-browser selectors before calling the
// shared role parser. Account aliases are always explicit.
auth_args :: proc(args: []string, normalized: ^[5]string, role_buffer: ^[64]u8) -> ([]string, soc.Auth_Command, bool) {
	if len(args) == 0 || len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return nil, {verb = .Help}, true
	}
	if len(args) > 8 {return nil, {}, false}
	account, role, product: string
	manual := false
	for i := 1; i < len(args); {
		flag := args[i]
		i += 1
		if flag == "--no-browser" {
			if manual || args[0] != "login" {return nil, {}, false}
			manual = true
			continue
		}
		if i == len(args) || args[i] == "" {return nil, {}, false}
		switch flag {
		case "--account":
			if account != "" {return nil, {}, false}
			account = args[i]
		case "--role":
			if role != "" {return nil, {}, false}
			role = args[i]
		case "--product":
			if product != "" {return nil, {}, false}
			product = args[i]
		case: return nil, {}, false
		}
		i += 1
	}
	if account == "" || role == "" {return nil, {}, false}
	prefix, separator, _ := strings.partition(role, ":")
	if separator != "" {
		if product != "" && prefix != product {return nil, {}, false}
	} else {
		if product == "" {product = "google-ads"}
		if len(product) >= len(role_buffer) || len(role) > len(role_buffer)-len(product)-1 {return nil, {}, false}
		n := copy(role_buffer[:], product)
		role_buffer[n] = ':'
		n += 1
		n += copy(role_buffer[n:], role)
		role = string(role_buffer[:n])
	}
	normalized^ = {args[0], "--account", account, "--role", role}
	command, parsed := soc.parse_auth(.Google_Marketing, normalized[:])
	return normalized[:], command, parsed
}
