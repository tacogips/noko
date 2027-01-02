package metamarketing_spec

import "core:strings"
import "core:unicode/utf8"

VERSION :: 1
FAMILY :: "meta-marketing"
HOST :: "graph.facebook.com"
ORIGIN :: "https://graph.facebook.com"
DEFAULT_VERSION :: "v25.0"
MAX_PAGE_BYTES :: 4 * 1024 * 1024
MAX_COLLECT_BYTES :: 64 * 1024 * 1024
MAX_PLAN_BYTES :: 1024 * 1024
MAX_QUERY_BYTES :: 4096

ID :: enum u16 {
    Invalid,
    Accounts_List,
    Accounts_Get,
    Campaigns_List,
    Campaigns_Get,
    Ad_Sets_List,
    Ad_Sets_Get,
    Ads_List,
    Ads_Get,
    Creatives_List,
    Creatives_Get,
    Insights,
    Graph_Get,
    Graph_Collect,
    Campaign_Create,
    Campaign_Update,
    Ad_Set_Create,
    Ad_Set_Update,
    Ad_Create,
    Ad_Update,
    Creative_Create,
    Creative_Update,
    Generic_Write,
    Graph_Post,
    Plan_Apply,
    Campaign_Delete,
    Ad_Set_Delete,
    Ad_Delete,
    Creative_Delete,
    Generic_Delete,
    Plan_Reconcile,
}

Role :: enum u8 {Invalid, Reader, Writer, Deleter}
Effect :: enum u8 {Invalid, Read, Local_Write, Submit, Delete, Reconcile}
Phase :: enum u8 {Invalid, Read, Publish_Plan, Post_Paused, Delete, Reconcile}
Shape :: enum u8 {Account_List, Account, Edge, Object, Graph, Collect, Create, Update, Post, Offline, Plan_File, Plan_Review}
Diagnostic :: enum u8 {Invalid, Valid}

FileRef :: struct {path: string, length: u64, sha256: [32]u8}
Selection :: struct {query: string}
Bounds :: struct {pages, items, bytes: u64}

Read :: struct {
    id, api_version, path: string,
    selection: Selection,
    bounds: Bounds,
}
Write :: struct {
    id, target_account, api_version, path, body: string,
    input: FileRef,
}
Delete :: struct {id, api_version, path: string}
Offline :: struct {target_account, path, body, destination: string}
Operands :: union {Read, Write, Delete, Offline}

Row :: struct {
    id: ID,
    name, qualified: string,
    role: Role,
    effect: Effect,
    phase: Phase,
    shape: Shape,
    edge: string,
    flags, example, rights, limits: string,
}

ROWS :: [?]Row{
    {.Accounts_List, "ads.ad-accounts.list", "noko.connector.meta-marketing.ads.ad-accounts.list", .Reader, .Read, .Read, .Account_List, "", "[--query QUERY]", "", "exact reader operation and target", "4 MiB per reply"},
    {.Accounts_Get, "ads.ad-accounts.get", "noko.connector.meta-marketing.ads.ad-accounts.get", .Reader, .Read, .Read, .Account, "", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Campaigns_List, "ads.campaigns.list", "noko.connector.meta-marketing.ads.campaigns.list", .Reader, .Read, .Read, .Edge, "campaigns", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Campaigns_Get, "ads.campaigns.get", "noko.connector.meta-marketing.ads.campaigns.get", .Reader, .Read, .Read, .Object, "", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Ad_Sets_List, "ads.ad-sets.list", "noko.connector.meta-marketing.ads.ad-sets.list", .Reader, .Read, .Read, .Edge, "adsets", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Ad_Sets_Get, "ads.ad-sets.get", "noko.connector.meta-marketing.ads.ad-sets.get", .Reader, .Read, .Read, .Object, "", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Ads_List, "ads.ads.list", "noko.connector.meta-marketing.ads.ads.list", .Reader, .Read, .Read, .Edge, "ads", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Ads_Get, "ads.ads.get", "noko.connector.meta-marketing.ads.ads.get", .Reader, .Read, .Read, .Object, "", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Creatives_List, "ads.ad-creatives.list", "noko.connector.meta-marketing.ads.ad-creatives.list", .Reader, .Read, .Read, .Edge, "adcreatives", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Creatives_Get, "ads.ad-creatives.get", "noko.connector.meta-marketing.ads.ad-creatives.get", .Reader, .Read, .Read, .Object, "", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Insights, "ads.insights.read", "noko.connector.meta-marketing.ads.insights.read", .Reader, .Read, .Read, .Edge, "insights", "--id ID [--query QUERY]", "--id 123", "exact reader operation and target", "4 MiB per reply"},
    {.Graph_Get, "graph.get", "noko.connector.meta-marketing.graph.get", .Reader, .Read, .Read, .Graph, "", "--api-version VERSION --path PATH [--query QUERY]", "--api-version v25.0 --path act_123", "exact reader operation and target", "4 MiB per reply"},
    {.Graph_Collect, "graph.collect", "noko.connector.meta-marketing.graph.collect", .Reader, .Read, .Read, .Collect, "", "--api-version VERSION --path PATH --max-pages N --max-items N --max-bytes N [--query QUERY]", "--api-version v25.0 --path act_123/campaigns --max-pages 2 --max-items 10 --max-bytes 65536", "exact reader operation and target", "1000 pages, 1000000 items, 64 MiB total, 4 MiB per reply"},
    {.Campaign_Create, "ads.campaign.create", "noko.connector.meta-marketing.ads.campaign.create", .Writer, .Submit, .Post_Paused, .Create, "campaigns", "--target-account ACCOUNT --body JSON --plan", "--target-account act_123 --body '{\"status\":\"PAUSED\"}' --plan", "exact writer operation and target", "one PAUSED POST, 300 s approval"},
    {.Campaign_Update, "ads.campaign.update", "noko.connector.meta-marketing.ads.campaign.update", .Writer, .Local_Write, .Publish_Plan, .Update, "", "--target-account ACCOUNT --id ID --body JSON --plan-out FILE --create-grant FILE --plan", "--target-account act_123 --id 456 --body '{\"status\":\"PAUSED\"}' --plan-out update.json --create-grant update.json --plan", "exact offline operation and create path", "1 MiB per plan"},
    {.Ad_Set_Create, "ads.adset.create", "noko.connector.meta-marketing.ads.adset.create", .Writer, .Submit, .Post_Paused, .Create, "adsets", "--target-account ACCOUNT --body JSON --plan", "--target-account act_123 --body '{\"status\":\"PAUSED\"}' --plan", "exact writer operation and target", "one PAUSED POST, 300 s approval"},
    {.Ad_Set_Update, "ads.adset.update", "noko.connector.meta-marketing.ads.adset.update", .Writer, .Local_Write, .Publish_Plan, .Update, "", "--target-account ACCOUNT --id ID --body JSON --plan-out FILE --create-grant FILE --plan", "--target-account act_123 --id 456 --body '{\"status\":\"PAUSED\"}' --plan-out update.json --create-grant update.json --plan", "exact offline operation and create path", "1 MiB per plan"},
    {.Ad_Create, "ads.ad.create", "noko.connector.meta-marketing.ads.ad.create", .Writer, .Submit, .Post_Paused, .Create, "ads", "--target-account ACCOUNT --body JSON --plan", "--target-account act_123 --body '{\"status\":\"PAUSED\"}' --plan", "exact writer operation and target", "one PAUSED POST, 300 s approval"},
    {.Ad_Update, "ads.ad.update", "noko.connector.meta-marketing.ads.ad.update", .Writer, .Local_Write, .Publish_Plan, .Update, "", "--target-account ACCOUNT --id ID --body JSON --plan-out FILE --create-grant FILE --plan", "--target-account act_123 --id 456 --body '{\"status\":\"PAUSED\"}' --plan-out update.json --create-grant update.json --plan", "exact offline operation and create path", "1 MiB per plan"},
    {.Creative_Create, "ads.adcreative.create", "noko.connector.meta-marketing.ads.adcreative.create", .Writer, .Submit, .Post_Paused, .Create, "adcreatives", "--target-account ACCOUNT --body JSON --plan", "--target-account act_123 --body '{\"status\":\"PAUSED\"}' --plan", "exact writer operation and target", "one PAUSED POST, 300 s approval"},
    {.Creative_Update, "ads.adcreative.update", "noko.connector.meta-marketing.ads.adcreative.update", .Writer, .Local_Write, .Publish_Plan, .Update, "", "--target-account ACCOUNT --id ID --body JSON --plan-out FILE --create-grant FILE --plan", "--target-account act_123 --id 456 --body '{\"status\":\"PAUSED\"}' --plan-out update.json --create-grant update.json --plan", "exact offline operation and create path", "1 MiB per plan"},
    {.Generic_Write, "generic.write", "noko.connector.meta-marketing.generic.write", .Writer, .Submit, .Post_Paused, .Post, "", "--target-account ACCOUNT --api-version VERSION --path PATH --body JSON --plan", "--target-account act_123 --api-version v25.0 --path act_123/campaigns --body '{\"status\":\"PAUSED\"}' --plan", "exact writer operation and target", "one PAUSED POST, 300 s approval"},
    {.Graph_Post, "graph.post", "noko.connector.meta-marketing.graph.post", .Writer, .Local_Write, .Publish_Plan, .Offline, "", "--target-account ACCOUNT --path PATH --body JSON --plan-out FILE --create-grant FILE --plan", "--target-account act_123 --path act_123/campaigns --body '{\"status\":\"PAUSED\"}' --plan-out pause.json --create-grant pause.json --plan", "exact offline operation and create path", "1 MiB per plan"},
    {.Plan_Apply, "plan.apply", "noko.connector.meta-marketing.plan.apply", .Writer, .Submit, .Post_Paused, .Plan_File, "", "--target-account ACCOUNT --api-version VERSION --input FILE --read-grant FILE --plan", "--target-account act_123 --api-version v25.0 --input pause.json --read-grant pause.json --plan", "exact writer operation and target and exact input path", "one PAUSED POST, 300 s approval"},
    {.Campaign_Delete, "ads.campaign.delete", "noko.connector.meta-marketing.ads.campaign.delete", .Deleter, .Delete, .Delete, .Object, "", "--id ID --plan", "--id 123 --plan", "exact deleter operation and target", "one confirmed DELETE, 300 s approval"},
    {.Ad_Set_Delete, "ads.adset.delete", "noko.connector.meta-marketing.ads.adset.delete", .Deleter, .Delete, .Delete, .Object, "", "--id ID --plan", "--id 123 --plan", "exact deleter operation and target", "one confirmed DELETE, 300 s approval"},
    {.Ad_Delete, "ads.ad.delete", "noko.connector.meta-marketing.ads.ad.delete", .Deleter, .Delete, .Delete, .Object, "", "--id ID --plan", "--id 123 --plan", "exact deleter operation and target", "one confirmed DELETE, 300 s approval"},
    {.Creative_Delete, "ads.adcreative.delete", "noko.connector.meta-marketing.ads.adcreative.delete", .Deleter, .Delete, .Delete, .Object, "", "--id ID --plan", "--id 123 --plan", "exact deleter operation and target", "one confirmed DELETE, 300 s approval"},
    {.Generic_Delete, "generic.delete", "noko.connector.meta-marketing.generic.delete", .Deleter, .Delete, .Delete, .Graph, "", "--api-version VERSION --path PATH --plan", "--api-version v25.0 --path act_123 --plan", "exact deleter operation and target", "one confirmed DELETE, 300 s approval"},
    {.Plan_Reconcile, "plan.reconcile", "noko.connector.meta-marketing.plan.reconcile", .Writer, .Reconcile, .Reconcile, .Plan_Review, "", "--related-grant plan.apply@ALIAS --target-account ACCOUNT --api-version VERSION --input FILE --read-grant FILE --intent ID --reader-account READER --reader-grant graph.get", "--related-grant plan.apply@fw --target-account act_123 --api-version v25.0 --input pause.json --read-grant pause.json --intent 12121212121212121212121212121212 --reader-account fr --reader-grant graph.get", "exact writer and related apply rights, exact input path and distinct graph.get reader", "1 MiB plan, 120 s, pinned broker, zero provider requests"},
}

get :: proc(id: ID) -> Row {
    if id <= .Invalid || int(id) > len(ROWS) {return {}}
    for row in ROWS {
        if row.id == id {return row}
    }
    return {}
}

resolve :: proc(name: string) -> ID {
    for row in ROWS {
        if name == row.name {return row.id}
    }
    return .Invalid
}

numeric :: proc(s: string) -> bool {
    if len(s) == 0 || len(s) > 512 {return false}
    for byte in transmute([]u8)s {
        if byte < '0' || byte > '9' {return false}
    }
    return true
}

account :: proc(s: string) -> bool {
    return strings.has_prefix(s, "act_") && numeric(s[4:])
}

api_version :: proc(s: string) -> bool {
    if len(s) < 4 || s[0] != 'v' {return false}
    major, minor, found := cut(s[1:], ".")
    return found && numeric(major) && numeric(minor)
}

graph_path :: proc(s: string) -> bool {
    base, edge, has_edge := cut(s, "/")
    if !has_edge {return numeric(base) || account(base)}
    if base == "me" {return edge == "adaccounts"}
    if edge == "insights" {return numeric(base) || account(base)}
    return account(base) && (edge == "campaigns" || edge == "adsets" ||
                             edge == "ads" || edge == "adcreatives")
}

write_path :: proc(s, target: string) -> bool {
    first, edge, more := cut(s, "/")
    return account(target) && first == target &&
           (!more || edge != "" && graph_path(s))
}

relative_path :: proc(s: string) -> bool {
    if s == "" || len(s) > 4096 {return false}
    rest := s
    for {
        part, tail, more := cut(rest, "/")
        if part == "" || part == "." || part == ".." {return false}
        for byte in transmute([]u8)part {
            if byte < 32 || byte == 127 || byte == '\\' {return false}
        }
        if !more {return utf8.valid_string(s)}
        rest = tail
    }
}

validate :: proc(id: ID, operands: Operands) -> Diagnostic {
    row := get(id)
    if row.id == .Invalid {return .Invalid}
    switch v in operands {
    case Read:
        if row.effect != .Read || !query_valid(v.selection.query) {return .Invalid}
        if row.shape == .Graph || row.shape == .Collect {
            if v.id != "" || !api_version(v.api_version) || !graph_path(v.path) {return .Invalid}
        } else {
            if v.api_version != "" || v.path != "" {return .Invalid}
            if row.shape == .Account_List {
                if v.id != "" {return .Invalid}
            } else if !numeric(v.id) {return .Invalid}
        }
        if row.shape == .Collect {
            if v.bounds.pages < 1 || v.bounds.pages > 1000 ||
               v.bounds.items < 1 || v.bounds.items > 1_000_000 ||
               v.bounds.bytes < 1 || v.bounds.bytes > MAX_COLLECT_BYTES {return .Invalid}
        } else if v.bounds != (Bounds{}) {return .Invalid}
    case Write:
        if row.effect != .Submit || v.id != "" || !account(v.target_account) {return .Invalid}
        if row.shape == .Plan_File {
            if v.path != "" || v.body != "" || !api_version(v.api_version) ||
               !relative_path(v.input.path) || v.input.length > MAX_PLAN_BYTES {return .Invalid}
        } else {
            if v.input != (FileRef{}) || v.body == "" || len(v.body) > MAX_PLAN_BYTES {return .Invalid}
            if row.shape == .Post {
                if !api_version(v.api_version) || !write_path(v.path, v.target_account) {return .Invalid}
            } else {
                if row.shape != .Create || v.api_version != "" || v.path != "" {return .Invalid}
            }
        }
    case Delete:
        if row.effect != .Delete {return .Invalid}
        if row.shape == .Object {
            if !numeric(v.id) || v.api_version != "" || v.path != "" {return .Invalid}
        } else if v.id != "" || !api_version(v.api_version) || !graph_path(v.path) {return .Invalid}
    case Offline:
        if row.effect != .Local_Write || !graph_path(v.path) ||
           (row.shape == .Update && (!numeric(v.path) || !account(v.target_account))) ||
           !offline_account(v.target_account) ||
           !relative_path(v.destination) || v.body == "" || len(v.body) > MAX_PLAN_BYTES {return .Invalid}
    }
    if operands == nil {return .Invalid}
    return .Valid
}

@(private)
cut :: proc(s, sep: string) -> (string, string, bool) {
    head, match, tail := strings.partition(s, sep)
    return head, tail, match != ""
}

offline_account :: proc(value: string) -> bool {
    if value == "" || len(value) > 512 || !utf8.valid_string(value) {return false}
    for c in value {
        if c < 32 || (c >= 127 && c <= 159) {return false}
    }
    return true
}
