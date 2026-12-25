#+test
#+build darwin
package main

import "core:testing"
import ins "../../instances"

@(test)
web_instance_grant_refuses_partial_and_mismatched_launches :: proc(t: ^testing.T) {
	none, ok := web_instance_grant(nil, nil, nil, "default", .User)
	testing.expect(t, ok && !none.catalog && !none.extra && none.launch == .User)
	both, both_ok := web_instance_grant("default", "project", "project", "default", .User)
	testing.expect(t, both_ok && both.catalog && both.extra && both.workflow_scope == .Project)
	Case :: struct {
		profile, scope, extra: Maybe(string),
	}
	for refused in ([]Case {
		{"default", nil, nil},
		{nil, "user", nil},
		{nil, nil, "project"},
		{"other", "user", nil},
		{"default", "auto", nil},
		{"default", "user", "user"},
		{"default", "user", "all"},
		{"", "user", nil},
	}) {
		grant, admitted := web_instance_grant(refused.profile, refused.scope, refused.extra, "default", .User)
		testing.expect(t, !admitted && !grant.catalog)
	}
}

@(test)
web_instance_admission_refuses_ungranted_selectors_without_io :: proc(t: ^testing.T) {
	grant, _ := web_instance_grant("default", "user", nil, "default", .User)
	admission := Web_Admission{grant = grant}
	defer web_admission_release(&admission)
	_, other := web_instance_admit(&admission, "report", .Project)
	_, unsafe := web_instance_admit(&admission, "../report", .Auto)
	testing.expect(t, other == ins.Error.Definition_Denied && unsafe == ins.Error.Definition_Denied)
	testing.expect(t, !admission.has_root && !admission.opened && !admission.selected)
}
