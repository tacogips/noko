#+test
package resend_execution

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "../../../approot"
import "../model"
import "../spec"
import "../storage"

@(test)
resend_writer_plans_compact_mail_and_reopens_intent :: proc(t: ^testing.T) {
	made, err := os.make_directory_temp("", "noko-resend-writer-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(made)
	home, resolved := os.get_absolute_path(made, context.temp_allocator)
	if !testing.expect(t, resolved == nil) {return}
	fd, opened := approot.open(home, .App, true)
	if !testing.expect(t, opened == .Ready) {return}
	root, private := storage.private_dir(posix.FD(fd))
	closed := posix.close(posix.FD(fd))
	if !testing.expect(t, private && closed == .OK) {return}

	policy_path := fmt.tprintf("%s/.noko/nokoapp/policy.json", home)
	policy := fmt.tprintf(`{{"version":1,"owner":{{"uid":%d,"device":%d,"inode":%d}},` +
		`"family":"resend","account":"writer","subject":"tenant-a","role":"writer",` +
		`"origin":"https://api.resend.com","credentialKind":"api-key",` +
		`"operations":["emails.batch","emails.send"],"targets":{{"domains":["example.com"],` +
		`"senders":["from@example.com"],"recipients":["to@example.com"]}},` +
		`"limits":{{"emails.batch":{{"bytes":8192,"items":100,"recipients":50,"schedule":3600,"attachments":1}},` +
		`"emails.send":{{"bytes":8192,"items":1,"recipients":50,"schedule":3600,"attachments":1}}}}}}`,
		posix.geteuid(), root.device, root.inode)
	if !testing.expect(t, os.write_entire_file(policy_path, policy, {.Read_User, .Write_User}) == nil) {return}
	env := Environment{home = home, now = proc(_: rawptr) -> i64 {return 1_800_000_000}}
	login := spec.Selection{mode = .Login, account = "writer", role = .Writer, subject = "tenant-a", policy = policy_path}
	created := account_command(&env, &login, "resend-writer-fixture")
	defer reply_destroy(&created)
	if !testing.expect_value(t, created.status, Status.Ok) {return}

	input := fmt.tprintf("%s/.noko/nokoapp/mail.json", home)
	mail :: `{"from":"Sender <from@example.com>","to":"to@example.com","subject":"Synthetic","text":"Fixture body",` +
		`"headers":{"X-Mixed-Case":"fixture"},"variables":{"MiXeD":{"nested":[1,true,null]}},` +
		`"future":{"KnownCase":["a",{"new":"field"}]}}`
	scheduled :: `{"from":"from@example.com","to":["to@example.com","to@example.com"],"subject":"Scheduled","html":"Body",` +
		`"attachments":[{"filename":"fixture.txt","content":"Zg=="}],"scheduled_at":"2027-01-15T09:02:00+01:00"}`
	batch := fmt.tprintf("[%s,%s]\n", mail, scheduled)
	payloads := [?]string{mail, batch}
	for payload, i in payloads {
		op := spec.get(.Emails_Send if i == 0 else .Emails_Batch)
		if !testing.expect(t, os.write_entire_file(input, payload, {.Read_User, .Write_User}) == nil) {return}
		args, parsed := spec.parse({op.name, "--account", "writer", "--grant", op.name,
			"--input", input, "--read-grant", input, "--paid-send", "--idempotency-key", "native-key", "--plan"})
		if !testing.expect(t, parsed) {return}
		plan := execute(&env, &args)
		defer reply_destroy(&plan)
		if !testing.expect_value(t, plan.status, Status.Ok) {return}
		doc: model.Document
		defer model.close(&doc)
		value, valid := model.open(&doc, string(plan.bytes), 8192)
		obj, object := value.(json.Object)
		if !testing.expect(t, valid && object) {return}
		messages, _ := model.integer(obj, "messages")
		recipients, _ := model.integer(obj, "recipients")
		attachments, _ := model.integer(obj, "attachments")
		scheduled_count, _ := model.integer(obj, "scheduled")
		testing.expect_value(t, messages, i64(i+1))
		testing.expect_value(t, recipients, i64(2*i+1))
		testing.expect_value(t, attachments, i64(i))
		testing.expect_value(t, scheduled_count, i64(i))
		intent, confirmation := model.text(obj, "intent"), model.text(obj, "confirmation")
		testing.expect(t, spec.hex_value(intent, 32) && spec.hex_value(confirmation, 64))

		args.mode, args.intent, args.confirm = .Apply, intent, confirmation
		changed := fmt.tprintf("%s ", payload)
		if !testing.expect(t, os.write_entire_file(input, changed, {.Read_User, .Write_User}) == nil) {return}
		refused := execute(&env, &args)
		defer reply_destroy(&refused)
		testing.expect_value(t, refused.status, Status.Denied)
		status := spec.Selection{id = op.id, mode = .Status, role = .Writer, account = "writer", grant = op.name, intent = intent}
		reopened := execute(&env, &status)
		defer reply_destroy(&reopened)
		if !testing.expect_value(t, reopened.status, Status.Ok) {return}
		status_doc: model.Document
		defer model.close(&status_doc)
		status_value, decoded := model.open(&status_doc, string(reopened.bytes), 8192)
		status_obj, status_object := status_value.(json.Object)
		ids, array := status_obj["ids"].(json.Array)
		testing.expect(t, decoded && status_object && model.text(status_obj, "state") == "planned" &&
			array && len(ids) == 0)
	}
}
