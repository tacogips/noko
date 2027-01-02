#+build darwin
package main

// Every name here is internal to runhost. The build must refuse each one with
// a not exported diagnostic.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.report_collect
	_ = runhost.report_confirm
	_ = runhost.report_read_one
	_ = runhost.report_list
	_ = runhost.report_observe
	_ = runhost.report_project
	_ = runhost.report_export_json
	_ = runhost.report_latest_event
	_ = runhost.Report_Collector{}
	_ = runhost.session_report_main
	_ = runhost.report_events_read
	_ = runhost.events_decode
	_ = runhost.progress_write_events
	_ = runhost.Events_Join{}
}
