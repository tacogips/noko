package connector_registry

// The discovery extension is closed over these IDs in lexicographic order.
Social_Family :: enum u8 {
	Invalid,
	Google_Analytics,
	Google_Marketing,
	Instagram,
	Meta_Marketing,
	Thread,
	TikTok_Business,
	X,
	YouTube,
}

social_family_name :: proc "contextless" (family: Social_Family) -> string {
	switch family {
	case .Invalid: return ""
	case .Google_Analytics: return "google-analytics"
	case .Google_Marketing: return "google-marketing"
	case .Instagram: return "instagram"
	case .Meta_Marketing: return "meta-marketing"
	case .Thread: return "thread"
	case .TikTok_Business: return "tiktok-business"
	case .X: return "x"
	case .YouTube: return "youtube"
	}
	return ""
}

social_family :: proc "contextless" (name: string) -> Social_Family {
	for family in Social_Family {
		if family != .Invalid && social_family_name(family) == name {return family}
	}
	return .Invalid
}

Social_Effect :: enum u8 {
	Reads_Local,
	Reads_Store,
	Writes_Store,
	Listens,
	Reads_Profile,
	Writes_Profile,
	Network,
}

Social_Result :: enum u8 {
	Invalid,
	Line,
	Report,
	Json,
	Snapshot,
	Stream,
	Text,
}

// Static projection of one executable spec row, in Family.operations order.
// Include the full command in syntax and examples and the canonical operation
// grant in each example. Descriptions specify the exact rights and limits.
Social_Operation :: struct {
	id, name:                 string, // noko.connector.F.OP and OP
	syntax, example, example2: string,
	effects:                  bit_set[Social_Effect; u8],
	effect, rights, limits:    string,
	result:                   Social_Result,
}

// Dispatch-only selectors. Words follow the family ID. An alias names a
// canonical operation and confers no grant. An empty operation denotes a
// strictly family-local command, such as auth status or graphql schema.
Social_Command :: struct {
	words:     []string,
	operation: string,
}

Social_Metadata :: struct {
	operations: []Social_Operation,
	commands:   []Social_Command,
	guide:      string, // static family setup, local inspection and usage
}
