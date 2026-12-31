package operator

import spec "../connectors/wrike/spec"

@(private)
WRIKE_COUNT :: spec.COUNT

@(private = "file")
PREFIX :: "noko connector wrike "
@(private = "file")
OPS := [?]string{
	"tasks.list",
	"tasks.get",
	"folders.list",
	"folders.get",
	"attachments.list",
	"attachments.get",
	"attachments.download",
	"tasks.create",
	"tasks.update",
	"folders.create",
	"folders.update",
	"groups.delete",
}

@(private = "file")
IDS := [?]string{
	"noko.connector.wrike.tasks.list",
	"noko.connector.wrike.tasks.get",
	"noko.connector.wrike.folders.list",
	"noko.connector.wrike.folders.get",
	"noko.connector.wrike.attachments.list",
	"noko.connector.wrike.attachments.get",
	"noko.connector.wrike.attachments.download",
	"noko.connector.wrike.tasks.create",
	"noko.connector.wrike.tasks.update",
	"noko.connector.wrike.folders.create",
	"noko.connector.wrike.folders.update",
	"noko.connector.wrike.groups.delete",
}

@(private = "file")
SYNOPSIS := [?]string{
	PREFIX + "tasks.list --account NAME --grant tasks.list --folder-id ID",
	PREFIX + "tasks.get --account NAME --grant tasks.get --id ID --select FIELDS",
	PREFIX + "folders.list --account NAME --grant folders.list --folder-id ID",
	PREFIX + "folders.get --account NAME --grant folders.get --id ID --select FIELDS",
	PREFIX + "attachments.list --account NAME --grant attachments.list --task-id ID",
	PREFIX + "attachments.get --account NAME --grant attachments.get --id ID --select FIELDS",
	PREFIX + "attachments.download --account NAME --grant attachments.download --id ID --destination PATH --sink-grant PATH",
	PREFIX + "tasks.create --account NAME --grant tasks.create --folder-id ID --title TITLE --plan",
	PREFIX + "tasks.update --account NAME --grant tasks.update --task-id ID --title TITLE --plan",
	PREFIX + "folders.create --account NAME --grant folders.create --parent-folder-id ID --title TITLE --plan",
	PREFIX + "folders.update --account NAME --grant folders.update --folder-id ID --title TITLE --plan",
	PREFIX + "groups.delete --account NAME --grant groups.delete --group-id ID --confirm-group-id ID --plan",
}

@(private = "file", rodata)
EXAMPLES := [WRIKE_COUNT]string{
	PREFIX + "tasks.list --account reader --grant tasks.list --folder-id F",
	PREFIX + "tasks.get --account reader --grant tasks.get --id T --select id",
	PREFIX + "folders.list --account reader --grant folders.list --folder-id F",
	PREFIX + "folders.get --account reader --grant folders.get --id F --select id",
	PREFIX + "attachments.list --account reader --grant attachments.list --task-id T",
	PREFIX + "attachments.get --account reader --grant attachments.get --id A --select id",
	PREFIX + "attachments.download --account reader --grant attachments.download --id A --destination /private/attachment.bin --sink-grant /private/attachment.bin",
	PREFIX + "tasks.create --account writer --grant tasks.create --folder-id F --title Example --plan",
	PREFIX + "tasks.update --account writer --grant tasks.update --task-id T --title Example --plan",
	PREFIX + "folders.create --account writer --grant folders.create --parent-folder-id F --title Example --plan",
	PREFIX + "folders.update --account writer --grant folders.update --folder-id F --title Example --plan",
	PREFIX + "groups.delete --account admin --grant groups.delete --group-id G --confirm-group-id G --plan",
}

@(private)
wrike_at :: proc "contextless" (index: int) -> (Entry, bool) {
	if index < 0 || index >= WRIKE_COUNT {return {}, false}
	row := spec.get(spec.ID(index + 1))
	if row.name != OPS[index] {return {}, false}
	condition := "current Wrike reader profile and exact named grant"
	effect := "reads the bound credential, may save a refresh and returns selected fields"
	if row.id == .Attachments_Download {
		condition = "current Wrike reader profile, exact named grant and exact private sink grant"
		effect = "streams one attachment to an explicitly granted private file"
	}
	if row.role == .Writer {
		condition = "current Wrike writer profile, exact named grant and confirmed intent"
		effect = "sends at most one confirmed task or folder change"
	}
	if row.role == .Admin {
		condition = "current Wrike admin profile, exact named grant, named group and confirmed deletion intent"
		effect = "sends at most one confirmed group removal"
	}
	return {
		op = .Connector, id = IDS[index], group = .Connector, label = row.name,
		syntax = SYNOPSIS[index], example = EXAMPLES[index], effect = {.Reads_Store, .Writes_Store, .Network},
		effect_in = effect, grant = .Connector_Operation, grant_text = row.name, condition = condition,
		offline = PREFIX + "--help --operations", limit = "120 seconds, 10 pages, 16 MiB, 300-second intent", result = .Json,
	}, true
}
