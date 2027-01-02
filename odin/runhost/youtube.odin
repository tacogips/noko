package runhost

import fp "../flowplan"
import youtube "../connectors/youtube/spec"

// Validate the complete typed grant. Unused fixed-array slots must be zero.
youtube_workflow_rights :: proc(view: fp.YouTube_View, grant: ^YouTube_Grant, preview: bool) -> bool {
	_, valid := youtube_workflow_command(view, grant, preview)
	return valid
}

youtube_workflow_command :: proc(view: fp.YouTube_View, grant: ^YouTube_Grant, preview: bool) -> (youtube.Command, bool) {
	if grant == nil || view.version != youtube.VERSION || grant.operation != view.operation ||
	   grant.account != view.account || !youtube.account_name(view.account) {return {}, false}
	row := youtube.get(view.operation)
	if row.id == .Invalid || youtube.validate(view.operation, view.operands) != .OK {return {}, false}
	command := youtube.Command{id = view.operation, account = view.account, operands = view.operands, mode = .Get}
	file := youtube.file_of(view.operands)
	if file.path != "" && (file.length == 0 || file.sha256 == {}) {return {}, false}
	read: Social_File_Grants
	if file.path != "" {
		read.paths[0], read.count = file.path, 1
		command.read_grant = file.path
	}
	expected := Social_Rights{read = read}
	if row.effect == .Mutation {
		command.mode = .Plan if preview else .Apply
		expected.reader_account, expected.reader_grant = grant.rights.reader_account, "channels"
		command.reader, command.reader_grant = expected.reader_account, expected.reader_grant
		if row.id == .Caption_Upload || row.id == .Video_Privacy {
			expected.related_count = 1
			expected.related[0] = {"videos", expected.reader_account}
			// The portable command receives the already checked related
			// operation as a structured grant below, without allocation.
		}
		if value, ok := view.operands.(youtube.Upload); ok {command.correlation = value.correlation}
	}
	if grant.rights != expected {return {}, false}
	if preview || row.effect != .Mutation {
		if grant.approval != {} {return {}, false}
	} else {
		a := grant.approval
		assertions := Social_Assertions{account = youtube.channel_of(view.operands)}
		if privacy, ok := view.operands.(youtube.Privacy); ok {assertions.status = privacy.privacy}
		if a.assertions != assertions || !native_approval_fields(true, a.apply, a.confirm) {return {}, false}
		command.intent, command.confirm = a.apply, a.confirm
		command.asserted_channel, command.asserted_privacy = assertions.account, assertions.status
	}
	if expected.related_count == 1 {command.related_operation, command.related_account = "videos", command.reader}
	return command, youtube.command_valid(command)
}
