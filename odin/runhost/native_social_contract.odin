package runhost

import "core:mem"
import fp "../flowplan"
import x "../connectors/x/spec"
import youtube "../connectors/youtube/spec"
import thread "../connectors/thread/spec"
import instagram "../connectors/instagram/spec"
import tiktokbusiness "../connectors/tiktokbusiness/spec"
import googlemarketing "../connectors/googlemarketing/spec"
import googleanalytics "../connectors/googleanalytics/spec"
import metamarketing "../connectors/metamarketing/spec"

// The family narrows these representational ceilings to the selected row.
SOCIAL_MAX_RELATED_GRANTS :: 16
SOCIAL_MAX_FILE_GRANTS :: 16

Social_Related_Grant :: struct {
	operation, account: string,
}

Social_File_Grants :: struct {
	paths: [SOCIAL_MAX_FILE_GRANTS]string,
	count: u8,
}

Social_Rights :: struct {
	x_origin, x_credential: string,
	reader_account, reader_grant: string,
	related: [SOCIAL_MAX_RELATED_GRANTS]Social_Related_Grant,
	related_count: u8,
	read, create, headers, body: Social_File_Grants,
	paid: bool,
}

Social_Assertions :: struct {
	id, path, status, account, name, customer_id, resource_name: string,
	manager_customer_id, client_customer_id: string,
	yes: bool,
}

Social_Approval :: struct {
	apply, confirm: string,
	assertions: Social_Assertions,
}

X_Grant :: struct {
	operation: x.ID,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
	primary: x.Right,
	choices: x.Choices,
}

YouTube_Grant :: struct {
	operation: youtube.ID,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
}

Thread_Grant :: struct {
	operation: thread.ID,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
}

Instagram_Grant :: struct {
	operation: instagram.ID,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
}

TikTok_Business_Grant :: struct {
	operation: tiktokbusiness.ID,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
}

Google_Marketing_Grant :: struct {
	operation: googlemarketing.ID,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
}

Google_Analytics_Grant :: struct {
	operation: googleanalytics.ID,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
}

Meta_Marketing_Grant :: struct {
	operation: metamarketing.ID,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
}

// Run returns a host result. Refused/Stopped are for provably unsent
// work, Lost is for any ambiguous delivery or publication, and Ok requires
// a durable, complete matching family result. Only the host publishes a
// workflow step result.
Social_Workflow_Hooks :: struct($View: typeid, $Grant: typeid) {
	preview: proc(View, ^Grant, Native_Connector_Preview) -> int,
	bind: proc(View, ^Grant, Native_Connector_Preview, bool) -> ([32]u8, bool),
	run: proc(^Native_Dispatch, []u8, mem.Allocator) -> (int, Native_Result),
}

X_Workflow_Hooks :: Social_Workflow_Hooks(fp.X_View, X_Grant)
YouTube_Workflow_Hooks :: Social_Workflow_Hooks(fp.YouTube_View, YouTube_Grant)
Thread_Workflow_Hooks :: Social_Workflow_Hooks(fp.Thread_View, Thread_Grant)
Instagram_Workflow_Hooks :: Social_Workflow_Hooks(fp.Instagram_View, Instagram_Grant)
TikTok_Business_Workflow_Hooks :: Social_Workflow_Hooks(fp.TikTok_Business_View, TikTok_Business_Grant)
Google_Marketing_Workflow_Hooks :: Social_Workflow_Hooks(fp.Google_Marketing_View, Google_Marketing_Grant)
Google_Analytics_Workflow_Hooks :: Social_Workflow_Hooks(fp.Google_Analytics_View, Google_Analytics_Grant)
Meta_Marketing_Workflow_Hooks :: Social_Workflow_Hooks(fp.Meta_Marketing_View, Meta_Marketing_Grant)
