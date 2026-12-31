package wrike_spec

Mode :: enum u8 {Invalid, Read, Query, Plan, Apply, Status, Login, Account_Status, Logout, Refresh}
Selection :: struct {
	mode: Mode,
	op: ID,
	account: string,
	grants: [ID]bool,
	options: [Option]string,
	seen: [Option]bool,
}

Option :: enum u8 {
	Account, Grant, ID, Folder, Task, Space, Project, Tenant, Select, Page_Size, Cursor,
	Destination, Sink_Grant, Query_File, Operation, Variables, Variables_File,
	Plan, Apply, Confirm, Status, Group, Confirm_Group, Title, Description,
	Task_Status, Importance, Responsible, Follower, Add_Responsible, Remove_Responsible,
	Custom_Status, Share, Add_Share, Remove_Share, Parent, Reader, Reader_Grant,
	Policy, Host, Role, Token_File, Access_Token, Correlation, Snapshot, Step,
}
FLAGS := [?]string{
	"--account", "--grant", "--id", "--folder-id", "--task-id", "--space-id", "--project-id",
	"--tenant", "--select", "--page-size", "--cursor", "--destination", "--sink-grant",
	"--query-file", "--operation", "--variables", "--variables-file",
	"--plan", "--apply", "--confirm", "--status", "--group-id", "--confirm-group-id",
	"--title", "--description", "--task-status", "--importance", "--responsible-ids",
	"--follower-ids", "--add-responsible-ids", "--remove-responsible-ids", "--custom-status-id",
	"--share-ids", "--add-share-ids", "--remove-share-ids", "--parent-folder-id",
	"--reader-account", "--reader-grant", "--policy", "--host", "--role", "--token-file",
	"--access-token", "--correlation", "--snapshot", "--step",
}

@(private)
only :: proc(s: ^Selection, allowed: ..Option) -> bool {
	for seen, i in s.seen {
		if !seen {continue}
		found := false
		for option in allowed {if i == option {found = true; break}}
		if !found {return false}
	}
	return true
}

parse :: proc(args: []string) -> (Selection, bool) {
	if len(args) == 0 {return {}, false}
	s: Selection
	first := 1
	switch args[0] {
	case "auth":
		if len(args) < 2 {return {}, false}
		first = 2
		switch args[1] {
		case "login": s.mode = .Login
		case "status": s.mode = .Account_Status
		case "logout": s.mode = .Logout
		case "refresh": s.mode = .Refresh
		case: return {}, false
		}
	case "query", "query-file", "operation":
		if len(args) < 2 || args[1] == "" {return {}, false}
		first = 2
		s.mode = .Query
		option := Option.Select
		if args[0] == "query-file" {option = .Query_File}
		if args[0] == "operation" {
			s.op = resolve_cli(args[1])
			if get(s.op).role != .Reader {return {}, false}
		} else {s.options[option], s.seen[option] = args[1], true}
	case:
		s.op = resolve_cli(args[0])
		if s.op == .Invalid {return {}, false}
		s.mode = .Read
	}
	for index := first; index < len(args); index += 1 {
		option: Option
		found := false
		for flag, candidate in FLAGS {
			if flag == args[index] {option, found = Option(candidate), true; break}
		}
		if !found || s.seen[option] && option != .Grant {return {}, false}
		s.seen[option] = true
		if option == .Plan {continue}
		index += 1
		if index == len(args) {return {}, false}
		v := args[index]
		if v == "" && option != .Description || len(v) > MAX_DOCUMENT {return {}, false}
		if option == .Grant {
			op := resolve(v)
			if op == .Invalid || s.grants[op] {return {}, false}
			s.grants[op] = true
		} else {s.options[option] = v}
	}
	s.account = s.options[.Account]
	if !account_name(s.account) {return {}, false}
	#partial switch s.mode {
	case .Login:
		return s, only(&s, .Account, .Host, .Role, .Policy, .Token_File, .Access_Token) &&
			host_valid(s.options[.Host]) && s.seen[.Role] && s.seen[.Policy] &&
			!(s.seen[.Token_File] && s.seen[.Access_Token])
	case .Account_Status, .Logout, .Refresh:
		return s, only(&s, .Account, .Host) && (!s.seen[.Host] || host_valid(s.options[.Host]))
	case .Query:
		if !only(&s, .Account, .Grant, .Select, .Operation, .Query_File, .Variables, .Variables_File,
		         .Destination, .Sink_Grant, .Host) || !s.seen[.Grant] ||
		   (s.seen[.Select] && s.seen[.Query_File]) || (s.seen[.Variables] && s.seen[.Variables_File]) {
			return {}, false
		}
		if s.op != .Invalid && (!s.grants[s.op] || s.seen[.Query_File] || s.seen[.Operation]) {return {}, false}
		for granted, op in s.grants {
			if granted && (get(op).role != .Reader || s.op != .Invalid && s.op != op) {return {}, false}
		}
	case .Read:
		if !s.grants[s.op] {return {}, false}
		for granted, op in s.grants {if granted && op != s.op {return {}, false}}
		if get(s.op).role == .Reader {
			if !only(&s, .Account, .Grant, .Host, .ID, .Folder, .Task, .Space, .Project, .Tenant, .Select,
			         .Page_Size, .Cursor, .Destination, .Sink_Grant) {return {}, false}
		} else if s.seen[.Status] {
			s.mode = .Status
			if !only(&s, .Account, .Grant, .Host, .Status, .Reader, .Reader_Grant) {return {}, false}
		} else {
			if !only(&s, .Account, .Grant, .Host, .Plan, .Apply, .Confirm, .ID, .Folder, .Task, .Group,
			          .Confirm_Group, .Title, .Description, .Task_Status, .Importance, .Responsible, .Follower,
			          .Add_Responsible, .Remove_Responsible, .Custom_Status, .Share, .Add_Share, .Remove_Share,
			          .Parent, .Reader, .Reader_Grant, .Correlation, .Snapshot, .Step) ||
			   s.seen[.Plan] == s.seen[.Apply] || s.seen[.Apply] != s.seen[.Confirm] ||
			   s.seen[.Snapshot] != s.seen[.Step] {return {}, false}
			s.mode = .Plan if s.seen[.Plan] else .Apply
		}
	case: return {}, false
	}
	return s, (!s.seen[.Host] || host_valid(s.options[.Host])) &&
		(s.seen[.Reader] == s.seen[.Reader_Grant]) &&
		(!s.seen[.Reader] || (account_name(s.options[.Reader]) && s.options[.Reader] != s.account))
}

// The typed builders enforce values. This shared shape gate also rejects
// foreign operand names before a workflow is compiled.
operand_options_valid :: proc(s: ^Selection) -> bool {
	o := s.seen
	if s.mode == .Read {
		if listing(s.op) {
			scope: int
			for option in ([?]Option{.Folder, .Project, .Space, .Task, .Tenant}) {if o[option] {scope += 1}}
			if scope != 1 || o[.ID] {return false}
			if o[.Project] && !valid_target(s.op, .Project) || o[.Space] && !valid_target(s.op, .Space) ||
			   o[.Task] && !valid_target(s.op, .Task) {return false}
		} else if !o[.ID] || o[.Folder] || o[.Project] || o[.Space] || o[.Task] || o[.Tenant] {
			return false
		}
		return (s.op == .Attachments_Download) == o[.Destination] && o[.Destination] == o[.Sink_Grant] &&
		       (s.op == .Tasks_List || !o[.Page_Size] && !o[.Cursor])
	}
	if s.mode != .Plan && s.mode != .Apply {return false}
	if s.op == .Groups_Delete {
		return o[.Group] && o[.Confirm_Group] && only(s, .Account, .Grant, .Host, .Group, .Confirm_Group,
		                                             .Plan, .Apply, .Confirm)
	}
	if o[.Group] || o[.Confirm_Group] || o[.ID] {return false}
	title, description := o[.Title], o[.Description]
	task := o[.Task_Status] || o[.Importance]
	create_task := o[.Responsible] || o[.Follower]
	update_task := o[.Custom_Status] || o[.Add_Responsible] || o[.Remove_Responsible]
	create_folder := o[.Share]
	update_folder := o[.Add_Share] || o[.Remove_Share]
	return o[.Folder] == (s.op == .Tasks_Create || s.op == .Folders_Update) &&
	       o[.Task] == (s.op == .Tasks_Update) && o[.Parent] == (s.op == .Folders_Create) &&
	       (!task || s.op == .Tasks_Create || s.op == .Tasks_Update) &&
	       (!create_task || s.op == .Tasks_Create) && (!update_task || s.op == .Tasks_Update) &&
	       (!create_folder || s.op == .Folders_Create) && (!update_folder || s.op == .Folders_Update) &&
	       (title || description || task || create_task || update_task || create_folder || update_folder) &&
	       (!(s.op == .Tasks_Create || s.op == .Folders_Create) || title)
}
