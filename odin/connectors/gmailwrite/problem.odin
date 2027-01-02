package connector_gmailwrite

// Empty in every shipped build. A value selects one seeded defect.
MUTANT :: #config(GMAIL_WRITE_MUTANT, "")

// Why a command failed, when the status alone does not say.
Problem :: enum u8 {
	None,
	No_Permission,
	Mail_File,
	Mail_Json,
	Mail_Field,
	Attachment_File,
	Attachment_Name,
	Attachment_Type,
	Too_Large,
	Original_Id,
	Original_Text,
	Original_Raw,
	Accepted_Unread,
	Memory,
}

// detail is a field name, a value or a borrowed path. lifetime: it points into
// the arguments or into the arena of Prepared, so it is used before
// prepared_destroy.
Trouble :: struct {
	problem: Problem,
	detail:  string,
}
