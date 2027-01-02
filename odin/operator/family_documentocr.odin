package operator

import spec "../connectors/documentocr/spec"

DOCUMENTOCR_COUNT :: spec.COUNT

@(private = "file")
OCR_COMMAND :: "noko connector " + spec.FAMILY + " "
@(private = "file")
OCR_ID :: "noko.connector." + spec.FAMILY + "."

@(private = "file")
OCR_Display :: struct {id, label, command, example: string}

@(private = "file")
ocr_display := [spec.ID]OCR_Display {
	.Invalid = {},
	.Processors_List = {OCR_ID + spec.P + "list", "List processors",
		OCR_COMMAND + spec.P + "list" + " --account NAME --grant " + spec.P + "list" + " --version v1" + spec.BASE + " [--all-pages] [--page-limit N] [--page-size N] [--page-token TOKEN]",
		OCR_COMMAND + spec.P + "list" + " --account ocr-read --grant " + spec.P + "list" + " --version v1 " + `--project demo-project --location us`},
	.Documents_List = {OCR_ID + spec.P + "dataset.listDocuments", "List dataset documents",
		OCR_COMMAND + spec.P + "dataset.listDocuments" + " --account NAME --grant " + spec.P + "dataset.listDocuments" + " --version v1beta3" + spec.BASE + spec.PROCESSOR + " [--body JSON] [--all-pages] [--page-limit N]",
		OCR_COMMAND + spec.P + "dataset.listDocuments" + " --account ocr-read --grant " + spec.P + "dataset.listDocuments" + " --version v1beta3 " + `--project demo-project --location us --processor scanner`},
	.Operation_Get = {OCR_ID + spec.OPERATION_GET, "Read an OCR operation state",
		OCR_COMMAND + spec.OPERATION_GET + " --account NAME --grant " + spec.OPERATION_GET + " --version v1" + spec.BASE + " --operation-id ID",
		OCR_COMMAND + spec.OPERATION_GET + " --account ocr-read --grant " + spec.OPERATION_GET + " --version v1 " + `--project demo-project --location us --operation-id example`},
	.Process = {OCR_ID + spec.P + "process", "Process one local document",
		OCR_COMMAND + spec.P + "process" + " --account NAME --grant " + spec.P + "process" + " --version v1" + spec.BASE + spec.PROCESSOR + " --file PATH --mime-type MIME --allow-input-read" + spec.PAID + spec.PLAN,
		OCR_COMMAND + spec.P + "process" + " --account ocr-write --grant " + spec.P + "process" + " --version v1 " + `--project demo-project --location us --processor scanner --file /private/input.pdf --mime-type application/pdf --allow-input-read --allow-paid --plan`},
	.Version_Process = {OCR_ID + spec.P + "processorVersions.process", "Process one local document with a processor version",
		OCR_COMMAND + spec.P + "processorVersions.process" + " --account NAME --grant " + spec.P + "processorVersions.process" + " --version v1" + spec.BASE + spec.PROCESSOR + spec.VERSION + " --file PATH --mime-type MIME --allow-input-read" + spec.PAID + spec.PLAN,
		OCR_COMMAND + spec.P + "processorVersions.process" + " --account ocr-write --grant " + spec.P + "processorVersions.process" + " --version v1 " + `--project demo-project --location us --processor scanner --processor-version stable --file /private/input.pdf --mime-type application/pdf --allow-input-read --allow-paid --plan`},
	.Batch = {OCR_ID + spec.P + "batchProcess", "Process one retained GCS object",
		OCR_COMMAND + spec.P + "batchProcess" + " --account NAME --grant " + spec.P + "batchProcess" + " --version v1" + spec.BASE + spec.PROCESSOR + spec.BATCH + spec.PAID + spec.PLAN,
		OCR_COMMAND + spec.P + "batchProcess" + " --account ocr-write --grant " + spec.P + "batchProcess" + " --version v1 " + `--project demo-project --location us --processor scanner --gcs-input gs://input-bucket/report.pdf --input-generation 123 --gcs-output gs://output-bucket/approval-1/ --storage-account storage --storage-grant buckets.get --storage-grant objects.get --storage-grant objects.list --ocr-reader ocr-read --reader-grant projects.locations.operations.get --allow-paid --plan`},
	.Version_Batch = {OCR_ID + spec.P + "processorVersions.batchProcess", "Process one retained GCS object with a processor version",
		OCR_COMMAND + spec.P + "processorVersions.batchProcess" + " --account NAME --grant " + spec.P + "processorVersions.batchProcess" + " --version v1" + spec.BASE + spec.PROCESSOR + spec.VERSION + spec.BATCH + spec.PAID + spec.PLAN,
		OCR_COMMAND + spec.P + "processorVersions.batchProcess" + " --account ocr-write --grant " + spec.P + "processorVersions.batchProcess" + " --version v1 " + `--project demo-project --location us --processor scanner --processor-version stable --gcs-input gs://input-bucket/report.pdf --input-generation 123 --gcs-output gs://output-bucket/approval-1/ --storage-account storage --storage-grant buckets.get --storage-grant objects.get --storage-grant objects.list --ocr-reader ocr-read --reader-grant projects.locations.operations.get --allow-paid --plan`},
	.Documents_Delete = {OCR_ID + spec.P + "dataset.batchDeleteDocuments", "Delete exact dataset document revisions",
		OCR_COMMAND + spec.P + "dataset.batchDeleteDocuments" + " --account NAME --grant " + spec.P + "dataset.batchDeleteDocuments" + " --version v1beta3" + spec.BASE + spec.PROCESSOR + " --documents JSON" + spec.PLAN,
		OCR_COMMAND + spec.P + "dataset.batchDeleteDocuments" + " --account ocr-delete --grant " + spec.P + "dataset.batchDeleteDocuments" + " --version v1beta3 " + `--project demo-project --location us --processor scanner --documents '[{"unmanagedDocId":{"docId":"example"},"revisionRef":{"revisionId":"rev1"}}]' --plan`},
}

documentocr_at :: proc "contextless" (index: int) -> (Entry, bool) {
	row := spec.at(index)
	if row.id == .Invalid {return {}, false}
	display := ocr_display[row.id]
	condition := "Dedicated bound Document OCR reader with an exact operation and version policy"
	if row.role == .Writer {condition = "Dedicated bound Document OCR writer, exact operation and version policy, explicit paid approval and one confirmed intent"}
	if row.role == .Deleter {condition = "Dedicated bound Document OCR deleter, exact operation and version policy, and the entire confirmed revision set"}
	effect: Effects = {.Reads_Store, .Writes_Store, .Network}
	detail := "checks private policy, may save a refreshed credential and sends a bounded Google read"
	if row.role != .Reader {detail = "checks private policy and sends at most one confirmed Google change"}
	if row.id == .Process || row.id == .Version_Process {
		effect += {.Reads_Local}
		condition = "Dedicated bound Document OCR writer, exact operation, version, file and MIME policy, and one paid confirmed intent"
	}
	if spec.is_batch(row.id) {
		condition = "Dedicated bound Document OCR writer, distinct OCR and Storage readers, exact grants, and one paid confirmed intent"
	}
	return {
		op = .Connector, id = display.id, group = .Connector,
		label = display.label, syntax = display.command, example = display.example,
		effect = effect,
		effect_in = detail,
		grant = .Connector_Operation, grant_text = row.operation, condition = condition,
		offline = OCR_COMMAND + "--help --operations", limit = "16 MiB output; 300-second effect approval",
		result = .Json,
	}, true
}
