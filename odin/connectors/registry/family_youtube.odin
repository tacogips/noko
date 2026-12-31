package connector_registry

import spec "../youtube/spec"

@(private = "file")
youtube_hosts := [1]string{spec.ORIGIN}

@(private = "file")
youtube_ops: [len(spec.ROWS)]Operation

@(private = "file")
youtube_social_ops: [len(spec.ROWS)]Social_Operation

@(private = "file")
youtube_commands := [?]Social_Command{{{"auth"}, ""}, {{"list"}, "subscriptions"}}

@(private = "file")
youtube_metadata := Social_Metadata{youtube_social_ops[:], youtube_commands[:], spec.GUIDE}

@(private = "file")
youtube_family := Family{
	id = "youtube", title = "YouTube", hosts = youtube_hosts[:], credential_hosts = youtube_hosts[:],
	credential_header = "Authorization", credential_prefix = "Bearer ", operations = youtube_ops[:], social = &youtube_metadata,
}

@(private = "file")
youtube_join :: proc "contextless" (out: []byte, pieces: []string) -> string {
	n := 0
	for piece in pieces {n += copy(out[n:], piece)}
	return string(out[:n])
}

@(private = "file")
youtube_help_storage: [len(spec.ROWS)][2][2048]byte

@(init, private = "file")
register_youtube :: proc "contextless" () {
	for row, i in spec.ROWS {
		prefix :: "noko connector youtube "
		effect := Effect.Read
		rights := "Exact reader operation, alias and provider target. YouTube readonly."
		limits := "One request. Response at most 64 MiB."
		effects: bit_set[Social_Effect; u8] = {.Network, .Reads_Store}
		explanation := "Reads YouTube data"
		example_options, syntax_options := "", ""
		role := "reader"
		if row.id == .Collect {
			rights = "Exact collect grant, readonly account and input path."
			limits = "8 MiB input and output. At most 500 videos and channels each, 500 liked videos, and 1000 requests."
			effects += {.Reads_Local}
		}
		if row.role == .Writer {
			role = "writer"
			effect = .Write
			if row.id == .Delete {effect = .Delete}
			rights = "Exact writer grant, force-ssl, expected channel and distinct channels reader grant."
			limits = "One effect request and channel identity checks. Response at most 64 MiB."
			explanation = "Applies an approved effect and records a private receipt"
			effects += {.Writes_Store}
			example_options = " --scope force-ssl --expected-channel UCowner --reader-account yr --reader-grant channels --plan"
			syntax_options = " --scope force-ssl --expected-channel CHANNEL --reader-account READER --reader-grant channels"
		}
		supplement, sample := "", ""
		if row.id == .Caption_Upload || row.id == .Video_Privacy {
			rights = "Exact writer, channels reader and videos reader rights. Checks ownership of the exact video."
			supplement, sample = " --related-grant videos@READER", " --related-grant videos@yr"
		}
		if row.id == .Caption_Upload {
			limits = "100 MiB input, 150-character caption name and 64 MiB response."
		}
		if row.id == .Video_Upload {
			limits = "256 GiB input. Private session and 8 MiB chunks except the final chunk. One send per phase."
			supplement, sample = " --correlation ACTION", " --correlation clip1"
		}
		if row.bounds.file != 0 {effects += {.Reads_Local}}
		result := Social_Result.Json
		if row.result == .Receipt {result = .Report}
		syntax_end := ""
		if row.effect == .Mutation {
			syntax_end = " (--plan | --apply ID --confirm DIGEST --confirm-account CHANNEL)"
			if row.id == .Video_Privacy {
				syntax_end = " (--plan | --apply ID --confirm DIGEST --confirm-account CHANNEL --confirm-status STATUS)"
			}
		}
		example_account := " --account yr --grant " if row.role == .Reader else " --account yw --grant "
		youtube_ops[i] = {row.name, effect, role}
		youtube_social_ops[i] = {id = row.qualified, name = row.name, effects = effects,
			effect = explanation, rights = rights, limits = limits, result = result,
			syntax = youtube_join(youtube_help_storage[i][0][:], {prefix, row.name, " --account ALIAS --grant ", row.name,
				syntax_options, supplement, " ", row.syntax, syntax_end}),
			example = youtube_join(youtube_help_storage[i][1][:], {prefix, row.name, example_account, row.name,
				example_options, sample, " ", row.example})}
	}
	add(&youtube_family)
}
