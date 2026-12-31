// Closed TikTok Business v1.3 operation inventory. No host or transport imports.
package tiktokbusiness_spec

import "core:slice"
import "core:strings"

FAMILY :: "tiktok-business"
HOST :: "business-api.tiktok.com"
ORIGIN :: "https://" + HOST
PREFIX :: "/open_api/v1.3/"
VERSION :: 1
API_VERSION :: "v1.3"
INPUT_LIMIT :: 65_536
BODY_LIMIT :: 8 * 1024 * 1024
ID_LIMIT :: 64
ID_COUNT :: 100
PAGE_LIMIT :: 1_000_000
PAGE_SIZE_LIMIT :: 1_000
ATTEMPTS :: 3

ID :: enum u16 {
	Invalid, Advertisers_List, Advertisers_Get, Campaigns_List, Adgroups_List, Ads_List,
	Reports_Integrated, Campaigns_Status_Update, Adgroups_Status_Update, Ads_Status_Update,
}

Role :: enum u8 {Invalid, Reader, Writer}
Effect :: enum u8 {Invalid, Read, Status_Update}
Phase :: enum u8 {Invalid, Query, Submit}
Bounds :: struct {input, response, attempts: int}
Row :: struct {
	id: ID,
	name, qualified, path: string,
	role: Role,
	effect: Effect,
	phase: Phase,
	id_key, fields: string,
	words: []string,
	method, syntax, help: string,
	bounds: Bounds,
}

BOUND :: Bounds{INPUT_LIMIT, BODY_LIMIT, ATTEMPTS}
PREFIX_ID :: "noko.connector.tiktok-business."
@(rodata)
ROWS := [9]Row{
	{.Advertisers_List, "advertisers.list", PREFIX_ID + "advertisers.list", PREFIX + "oauth2/advertiser/get/", .Reader, .Read, .Query, "", "", []string{"advertisers", "list"}, "GET", "", "List policy-approved advertisers using the pinned application credential.", BOUND},
	{.Advertisers_Get, "advertisers.get", PREFIX_ID + "advertisers.get", PREFIX + "advertiser/info/", .Reader, .Read, .Query, "", `["advertiser_id","name","status","timezone","currency"]`, []string{"advertisers", "get"}, "GET", "--advertiser-id ID", "Read one advertiser.", BOUND},
	{.Campaigns_List, "campaigns.list", PREFIX_ID + "campaigns.list", PREFIX + "campaign/get/", .Reader, .Read, .Query, "campaign_ids", `["campaign_id","campaign_name","operation_status","secondary_status","create_time","modify_time"]`, []string{"campaigns", "list"}, "GET", "--advertiser-id ID [--ids IDS] [--page N] [--page-size N]", "List campaigns on one checked page.", BOUND},
	{.Adgroups_List, "adgroups.list", PREFIX_ID + "adgroups.list", PREFIX + "adgroup/get/", .Reader, .Read, .Query, "adgroup_ids", `["adgroup_id","campaign_id","adgroup_name","operation_status","secondary_status","create_time","modify_time"]`, []string{"adgroups", "list"}, "GET", "--advertiser-id ID [--ids IDS] [--page N] [--page-size N]", "List ad groups on one checked page.", BOUND},
	{.Ads_List, "ads.list", PREFIX_ID + "ads.list", PREFIX + "ad/get/", .Reader, .Read, .Query, "ad_ids", `["ad_id","adgroup_id","campaign_id","ad_name","operation_status","secondary_status","create_time","modify_time"]`, []string{"ads", "list"}, "GET", "--advertiser-id ID [--ids IDS] [--page N] [--page-size N]", "List ads on one checked page.", BOUND},
	{.Reports_Integrated, "reports.integrated", PREFIX_ID + "reports.integrated", PREFIX + "report/integrated/get/", .Reader, .Read, .Query, "", "", []string{"reports", "integrated"}, "GET", "--request JSON | --input FILE --read-grant FILE", "Read a BASIC report covering at most 31 inclusive UTC dates.", BOUND},
	{.Campaigns_Status_Update, "campaigns.status.update", PREFIX_ID + "campaigns.status.update", PREFIX + "campaign/status/update/", .Writer, .Status_Update, .Submit, "campaign_ids", "", []string{"campaigns", "status", "update"}, "POST", "--advertiser-id ID --resource-id ID --resource-family MANUAL --status ENABLE|DISABLE", "Change the status of exactly one manual campaign.", BOUND},
	{.Adgroups_Status_Update, "adgroups.status.update", PREFIX_ID + "adgroups.status.update", PREFIX + "adgroup/status/update/", .Writer, .Status_Update, .Submit, "adgroup_ids", "", []string{"adgroups", "status", "update"}, "POST", "--advertiser-id ID --resource-id ID --resource-family MANUAL --status ENABLE|DISABLE", "Change the status of exactly one manual ad group.", BOUND},
	{.Ads_Status_Update, "ads.status.update", PREFIX_ID + "ads.status.update", PREFIX + "ad/status/update/", .Writer, .Status_Update, .Submit, "ad_ids", "", []string{"ads", "status", "update"}, "POST", "--advertiser-id ID --resource-id ID --resource-family MANUAL --status ENABLE|DISABLE", "Change the status of exactly one manual ad.", BOUND},
}

get :: proc(id: ID) -> Row {
	if id < ID.Advertisers_List || id > ID.Ads_Status_Update {return {}}
	return ROWS[int(id)-1]
}

resolve :: proc(name: string) -> ID {
	for row in ROWS {if row.name == name {return row.id}}
	return .Invalid
}

select :: proc(words: []string) -> (ID, int) {
	if len(words) == 0 {return .Invalid, 0}
	if id := resolve(words[0]); id != .Invalid {return id, 1}
	for row in ROWS {
		n := len(row.words)
		if len(words) >= n && slice.equal(words[:n], row.words) {return row.id, n}
	}
	return .Invalid, 0
}

File_Ref :: struct {path: string, length: u64, sha256: [32]u8}
Advertiser_List :: struct {}
Advertiser_Get :: struct {advertiser: string}
Selection :: struct {ids: [ID_COUNT]string, count: int}
Pagination :: struct {page, size: u32}
Campaigns :: struct {advertiser: string, selection: Selection, page: Pagination}
Adgroups :: distinct Campaigns
Ads :: distinct Campaigns
Dimensions :: [5]string
Metrics :: [10]string
Report :: struct {
	advertiser, start_date, end_date, level: string,
	dimensions: Dimensions,
	metrics: Metrics,
	dimension_count, metric_count: int,
	page: Pagination,
}
Report_File :: struct {advertiser: string, file: File_Ref}
Update :: struct {advertiser, resource, family, status, after_receipt: string}
Campaign_Update :: distinct Update
Adgroup_Update :: distinct Update
Ad_Update :: distinct Update
Operands :: union {
	Advertiser_List, Advertiser_Get, Campaigns, Adgroups, Ads, Report, Report_File,
	Campaign_Update, Adgroup_Update, Ad_Update,
}
Diagnostic :: enum u8 {Invalid, Ok, Operation, Target, Selection, Page, Report, File, Update}

decimal_id :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > ID_LIMIT || s[0] < '1' || s[0] > '9' {return false}
	for c in s {if c < '0' || c > '9' {return false}}
	return true
}

alias_valid :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 64 || s[0] < 'a' || s[0] > 'z' {return false}
	for c in s {if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return false}}
	return true
}

page_valid :: proc(p: Pagination) -> bool {
	return p.page >= 1 && p.page <= PAGE_LIMIT && p.size >= 1 && p.size <= PAGE_SIZE_LIMIT
}

selection_valid :: proc(s: ^Selection) -> bool {
	if s.count < 0 || s.count > len(s.ids) {return false}
	for id, i in s.ids {
		if i < s.count {
			if !decimal_id(id) || slice.contains(s.ids[:i], id) {return false}
		} else if id != "" {return false}
	}
	return true
}

LEVELS :: [4]string{"AUCTION_ADVERTISER", "AUCTION_CAMPAIGN", "AUCTION_ADGROUP", "AUCTION_AD"}
DIMENSIONS :: [5]string{"advertiser_id", "campaign_id", "adgroup_id", "ad_id", "stat_time_day"}
METRICS :: [10]string{"spend", "impressions", "clicks", "ctr", "cpc", "cpm", "reach", "conversion", "cost_per_conversion", "video_play_actions"}

set_valid :: proc(values: []string, count: int, allowed: []string) -> bool {
	if count < 1 || count > len(values) {return false}
	for value, i in values {
		if i < count {
			if !slice.contains(allowed, value) || slice.contains(values[:i], value) {return false}
		} else if value != "" {return false}
	}
	return true
}

date :: proc(s: string) -> (int, bool) {
	if len(s) != 10 || s[4] != '-' || s[7] != '-' {return 0, false}
	for c, i in s {
		if i != 4 && i != 7 && (c < '0' || c > '9') {return 0, false}
	}
	y := int(s[0]-'0')*1000 + int(s[1]-'0')*100 + int(s[2]-'0')*10 + int(s[3]-'0')
	m := int(s[5]-'0')*10 + int(s[6]-'0')
	d := int(s[8]-'0')*10 + int(s[9]-'0')
	if y == 0 || m < 1 || m > 12 || d < 1 {return 0, false}
	days := [12]int{31,28,31,30,31,30,31,31,30,31,30,31}
	if y%4 == 0 && (y%100 != 0 || y%400 == 0) {days[1] = 29}
	if d > days[m-1] {return 0, false}
	prior := y-1
	ordinal := prior*365 + prior/4 - prior/100 + prior/400 + d
	for n in days[:m-1] {ordinal += n}
	return ordinal, true
}

list_valid :: proc(input: Campaigns) -> Diagnostic {
	value := input
	if !decimal_id(value.advertiser) {return .Target}
	if !selection_valid(&value.selection) {return .Selection}
	if !page_valid(value.page) {return .Page}
	return .Ok
}

report_valid :: proc(input: Report) -> Diagnostic {
	value := input
	if !decimal_id(value.advertiser) {return .Target}
	if !page_valid(value.page) {return .Page}
	start, start_ok := date(value.start_date)
	end, end_ok := date(value.end_date)
	levels := LEVELS
	dimensions := DIMENSIONS
	metrics := METRICS
	if !start_ok || !end_ok || end < start || end-start > 30 ||
	   !slice.contains(levels[:], value.level) ||
	   !set_valid(value.dimensions[:], value.dimension_count, dimensions[:]) ||
	   !set_valid(value.metrics[:], value.metric_count, metrics[:]) {return .Report}
	return .Ok
}

update_valid :: proc(value: Update) -> Diagnostic {
	if !decimal_id(value.advertiser) || !decimal_id(value.resource) {return .Target}
	if value.family != "MANUAL" || (value.status != "ENABLE" && value.status != "DISABLE") {return .Update}
	if value.after_receipt != "" {
		if len(value.after_receipt) != 32 {return .Update}
		nonzero := false
		for c in value.after_receipt {
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return .Update}
			if c != '0' {nonzero = true}
		}
		if !nonzero {return .Update}
	}
	return .Ok
}

validate :: proc(id: ID, operands: Operands) -> Diagnostic {
	switch value in operands {
	case Advertiser_List: if id == .Advertisers_List {return .Ok}
	case Advertiser_Get:
		if id == .Advertisers_Get {return .Ok if decimal_id(value.advertiser) else .Target}
	case Campaigns: if id == .Campaigns_List {return list_valid(value)}
	case Adgroups: if id == .Adgroups_List {return list_valid(Campaigns(value))}
	case Ads: if id == .Ads_List {return list_valid(Campaigns(value))}
	case Report: if id == .Reports_Integrated {return report_valid(value)}
	case Report_File:
		if id != .Reports_Integrated {return .Operation}
		if !decimal_id(value.advertiser) {return .Target}
		if !file_path(value.file.path) || value.file.length == 0 || value.file.length > INPUT_LIMIT ||
		   value.file.sha256 == {} {return .File}
		return .Ok
	case Campaign_Update: if id == .Campaigns_Status_Update {return update_valid(Update(value))}
	case Adgroup_Update: if id == .Adgroups_Status_Update {return update_valid(Update(value))}
	case Ad_Update: if id == .Ads_Status_Update {return update_valid(Update(value))}
	}
	return .Operation
}

file_path :: proc(path: string) -> bool {
	if path == "" || len(path) > 4096 {return false}
	rest := path
	for {
		part, slash, tail := strings.partition(rest, "/")
		if part == "" || len(part) > 255 || part == "." || part == ".." {return false}
		for c in part {if c < 0x20 || c == 0x7f || c == '\\' {return false}}
		if slash == "" {return true}
		rest = tail
	}
}
