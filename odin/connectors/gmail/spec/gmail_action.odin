// Closed source grammar for saved Gmail actions.
package gmail_action_spec

VERSION :: 1
FAMILY :: "gmail"

ID :: enum u8 {
	Invalid,
	Profile,
	Labels,
	Message_Get,
	Thread_Get,
	Messages_List,
	Messages_Search,
	Threads_List,
	Attachment_Get,
	Digest,
	Drafts_List,
	Draft_Get,
	Draft_Create_Mail,
	Draft_Update,
	Draft_Delete,
	Draft_Reply,
	Draft_Forward,
	Send_Message,
	Send_Reply,
	Send_Forward,
	Send_Draft,
	Modify_Message_Labels,
	Modify_Thread_Labels,
	Batch_Modify_Message_Labels,
	Trash_Message,
	Untrash_Message,
	Trash_Thread,
	Untrash_Thread,
	Delete_Message,
	Delete_Thread,
	Batch_Delete_Messages,
	Create_Label,
	Update_Label,
	Delete_Label,
	Import_Message,
	Insert_Message,
}

Role :: enum u8 {Invalid, Reader, Draft, Sender, Threads, Message_Box}
Effect :: enum u8 {Invalid, Read, Write, Delete, Send}
Allowance :: enum u8 {None, Send, Modify, Delete, Labels, Import, Insert}
Option :: enum u8 {
	Id,
	Message,
	Q,
	After,
	First,
	Save,
	Mail_Hash,
	Thread,
	As_Attachment,
	Ids,
	Add,
	Remove,
	Label,
	Raw_Hash,
	Label_Ids,
	Thread_Id,
	Internal_Date_Source,
	Deleted,
	Never_Mark_Spam,
	Process_For_Calendar,
}

Options :: bit_set[Option]

Row :: struct {
	id: ID,
	name, registry_family, registry_id, scope: string,
	role: Role,
	effect: Effect,
	allowance: Allowance,
	reader: string,
	required, optional: Options,
}

READONLY :: "https://www.googleapis.com/auth/gmail.readonly"
COMPOSE :: "https://www.googleapis.com/auth/gmail.compose"
SEND :: "https://www.googleapis.com/auth/gmail.send"
MODIFY :: "https://www.googleapis.com/auth/gmail.modify"
INSERT :: "https://www.googleapis.com/auth/gmail.insert"
FULL_MAIL :: "https://mail.google.com/"

@(private, rodata)
ROWS := #partial [ID]Row{
	.Profile = {.Profile, "profile", "gmail", "profile", READONLY, .Reader, .Read, .None, "", {}, {}},
	.Labels = {.Labels, "labels", "gmail", "labels", READONLY, .Reader, .Read, .None, "", {}, {}},
	.Message_Get = {.Message_Get, "message_get", "gmail", "message_get", READONLY, .Reader, .Read, .None, "", {.Id}, {}},
	.Thread_Get = {.Thread_Get, "thread_get", "gmail", "thread_get", READONLY, .Reader, .Read, .None, "", {.Id}, {}},
	.Messages_List = {.Messages_List, "messages_list", "gmail", "messages_list", READONLY, .Reader, .Read, .None, "", {}, {.Q, .First, .After}},
	.Messages_Search = {.Messages_Search, "messages_search", "gmail", "messages_search", READONLY, .Reader, .Read, .None, "", {.Q}, {.First, .After}},
	.Threads_List = {.Threads_List, "threads_list", "gmail", "threads_list", READONLY, .Reader, .Read, .None, "", {}, {.Q, .First, .After}},
	.Attachment_Get = {.Attachment_Get, "attachment_get", "gmail", "attachment_get", READONLY, .Reader, .Read, .None, "", {.Message, .Id}, {.Save}},
	.Digest = {.Digest, "digest", "gmail", "digest", READONLY, .Reader, .Read, .None, "", {.Q}, {.First}},
	.Drafts_List = {.Drafts_List, "drafts_list", "gmail-write", "drafts_list", READONLY, .Draft, .Read, .None, "", {}, {.Q, .First, .After}},
	.Draft_Get = {.Draft_Get, "draft_get", "gmail-write", "draft_get", READONLY, .Draft, .Read, .None, "", {.Id}, {}},
	.Draft_Create_Mail = {.Draft_Create_Mail, "draft_create_mail", "gmail-write", "draft_create", COMPOSE, .Draft, .Write, .None, "", {.Mail_Hash}, {.Thread}},
	.Draft_Update = {.Draft_Update, "draft_update", "gmail-write", "draft_update", COMPOSE, .Draft, .Write, .None, "", {.Id, .Mail_Hash}, {.Thread}},
	.Draft_Delete = {.Draft_Delete, "draft_delete", "gmail-write", "draft_delete", COMPOSE, .Draft, .Delete, .None, "", {.Id}, {}},
	.Draft_Reply = {.Draft_Reply, "draft_reply", "gmail-write", "draft_reply", COMPOSE, .Draft, .Write, .None, "message_get", {.Message, .Mail_Hash}, {}},
	.Draft_Forward = {.Draft_Forward, "draft_forward", "gmail-write", "draft_forward", COMPOSE, .Draft, .Write, .None, "message_get", {.Message, .Mail_Hash}, {.As_Attachment}},
	.Send_Message = {.Send_Message, "send_message", "gmail-write", "send_message", SEND, .Sender, .Send, .Send, "", {.Mail_Hash}, {.Thread}},
	.Send_Reply = {.Send_Reply, "send_reply", "gmail-write", "send_reply", SEND, .Sender, .Send, .Send, "message_get", {.Message, .Mail_Hash}, {}},
	.Send_Forward = {.Send_Forward, "send_forward", "gmail-write", "send_forward", SEND, .Sender, .Send, .Send, "message_get", {.Message, .Mail_Hash}, {.As_Attachment}},
	.Send_Draft = {.Send_Draft, "send_draft", "gmail-write", "send_draft", SEND, .Sender, .Send, .Send, "draft_get", {.Id}, {}},
	.Modify_Message_Labels = {.Modify_Message_Labels, "modify_message_labels", "gmail-mailbox", "modify_message_labels", MODIFY, .Threads, .Write, .Modify, "", {.Id}, {.Add, .Remove}},
	.Modify_Thread_Labels = {.Modify_Thread_Labels, "modify_thread_labels", "gmail-mailbox", "modify_thread_labels", MODIFY, .Threads, .Write, .Modify, "", {.Id}, {.Add, .Remove}},
	.Batch_Modify_Message_Labels = {.Batch_Modify_Message_Labels, "batch_modify_message_labels", "gmail-mailbox", "batch_modify_message_labels", MODIFY, .Threads, .Write, .Modify, "", {.Ids}, {.Add, .Remove}},
	.Trash_Message = {.Trash_Message, "trash_message", "gmail-mailbox", "trash_message", MODIFY, .Threads, .Write, .Modify, "", {.Id}, {}},
	.Untrash_Message = {.Untrash_Message, "untrash_message", "gmail-mailbox", "untrash_message", MODIFY, .Threads, .Write, .Modify, "", {.Id}, {}},
	.Trash_Thread = {.Trash_Thread, "trash_thread", "gmail-mailbox", "trash_thread", MODIFY, .Threads, .Write, .Modify, "", {.Id}, {}},
	.Untrash_Thread = {.Untrash_Thread, "untrash_thread", "gmail-mailbox", "untrash_thread", MODIFY, .Threads, .Write, .Modify, "", {.Id}, {}},
	.Delete_Message = {.Delete_Message, "delete_message", "gmail-mailbox", "delete_message", FULL_MAIL, .Message_Box, .Delete, .Delete, "", {.Id}, {}},
	.Delete_Thread = {.Delete_Thread, "delete_thread", "gmail-mailbox", "delete_thread", FULL_MAIL, .Message_Box, .Delete, .Delete, "", {.Id}, {}},
	.Batch_Delete_Messages = {.Batch_Delete_Messages, "batch_delete_messages", "gmail-mailbox", "batch_delete_messages", FULL_MAIL, .Message_Box, .Delete, .Delete, "", {.Ids}, {}},
	.Create_Label = {.Create_Label, "create_label", "gmail-mailbox", "create_label", MODIFY, .Threads, .Write, .Labels, "", {.Label}, {}},
	.Update_Label = {.Update_Label, "update_label", "gmail-mailbox", "update_label", MODIFY, .Threads, .Write, .Labels, "", {.Id, .Label}, {}},
	.Delete_Label = {.Delete_Label, "delete_label", "gmail-mailbox", "delete_label", MODIFY, .Threads, .Delete, .Labels, "", {.Id}, {}},
	.Import_Message = {.Import_Message, "import_message", "gmail-ingest", "import_message", FULL_MAIL, .Message_Box, .Write, .Import, "", {.Raw_Hash}, {.Label_Ids, .Thread_Id, .Internal_Date_Source, .Deleted, .Never_Mark_Spam, .Process_For_Calendar}},
	.Insert_Message = {.Insert_Message, "insert_message", "gmail-ingest", "insert_message", FULL_MAIL, .Message_Box, .Write, .Insert, "", {.Raw_Hash}, {.Label_Ids, .Thread_Id, .Internal_Date_Source, .Deleted}},
}

@(rodata)
NAMES := [Option]string{
	.Id = "id",
	.Message = "message",
	.Q = "q",
	.After = "after",
	.First = "first",
	.Save = "save",
	.Mail_Hash = "mailSha256",
	.Thread = "thread",
	.As_Attachment = "as-attachment",
	.Ids = "ids",
	.Add = "add",
	.Remove = "remove",
	.Label = "label",
	.Raw_Hash = "rawSha256",
	.Label_Ids = "labelIds",
	.Thread_Id = "threadId",
	.Internal_Date_Source = "internalDateSource",
	.Deleted = "deleted",
	.Never_Mark_Spam = "neverMarkSpam",
	.Process_For_Calendar = "processForCalendar",
}

@(rodata)
LIMITS := [Option]int{
	.Id = 128,
	.Message = 128,
	.Q = 4096,
	.After = 4096,
	.First = 3,
	.Save = 1023,
	.Mail_Hash = 64,
	.Thread = 128,
	.As_Attachment = 4,
	.Ids = 128999,
	.Add = 12899,
	.Remove = 12899,
	.Label = 1048576,
	.Raw_Hash = 64,
	.Label_Ids = 1048576,
	.Thread_Id = 128,
	.Internal_Date_Source = 12,
	.Deleted = 5,
	.Never_Mark_Spam = 5,
	.Process_For_Calendar = 5,
}

get :: proc "contextless" (id: ID) -> Row {
	if int(id) >= len(ROWS) {return {}}
	return ROWS[id]
}

resolve :: proc "contextless" (name: string) -> ID {
	if name == "" {return .Invalid}
	for row in ROWS {
		if row.name == name {return row.id}
	}
	return .Invalid
}

qualified :: proc "contextless" (name: string) -> ID {
	prefix :: FAMILY + "."
	if len(name) <= len(prefix) || name[:len(prefix)] != prefix {return .Invalid}
	return resolve(name[len(prefix):])
}
