package googlemarketing_spec

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

FAMILY :: "google-marketing"
VERSION :: 1
RESPONSE_BYTES :: 8 * 1024 * 1024
REQUEST_BYTES :: 256 * 1024
ID_BYTES :: 512
BUDGET_MAX :: 500_000_000

Role :: enum u8 {Invalid, Reader, Writer, Deleter, Admin}
Product :: enum u8 {Invalid, Ads, AdSense, AdMob, Analytics_Data, Search_Console}
Effect :: enum u8 {Invalid, Read, Validate, Local_Plan, Write, Delete}
Phase :: enum u8 {Invalid, Submit, Invite, Lookup, Accept}
Method :: enum u8 {None, GET, POST}
Diagnostic :: enum u8 {Invalid, Operand, Valid}
File_Ref :: struct {path: string, length: u64, sha256: [32]u8}
FileRef :: File_Ref
Selection :: struct {operation: ID, operands: Operands}
Bounds :: struct {request_bytes, response_bytes: u64, requests, seconds: u32}
ID :: enum u16 {
    Invalid = 0,
    Google_Ads_Accessible_Customers = 1,
    Google_Ads_Search = 2,
    Google_Ads_Agency_Search = 3,
    Google_Ads_Keyword_Ideas = 4,
    Adsense_Accounts = 5,
    Adsense_Sites = 6,
    Adsense_Ad_Clients = 7,
    Adsense_Payments = 8,
    Adsense_Policy_Issues = 9,
    Adsense_Report = 10,
    Admob_Accounts = 11,
    Admob_Apps = 12,
    Admob_Adunits = 13,
    Admob_Mediation_Groups = 14,
    Admob_Ad_Sources = 15,
    Admob_Network_Report = 16,
    Admob_Mediation_Report = 17,
    Analytics_Data_Metadata = 18,
    Analytics_Data_Run_Report = 19,
    Analytics_Data_Check_Compatibility = 20,
    Search_Console_Sites = 21,
    Search_Console_Search_Analytics = 22,
    Search_Console_Inspect = 23,
    Google_Ads_Campaigns_Create = 24,
    Google_Ads_Campaigns_Create_Validate = 25,
    Admob_Adunits_Create_Native_Plan = 26,
    Google_Ads_Remove_Campaigns = 27,
    Google_Ads_Remove_Campaigns_Validate = 28,
    Google_Ads_Remove_Campaign_Budgets = 29,
    Google_Ads_Remove_Campaign_Budgets_Validate = 30,
    Google_Ads_Remove_Ad_Groups = 31,
    Google_Ads_Remove_Ad_Groups_Validate = 32,
    Google_Ads_Remove_Ad_Group_Ads = 33,
    Google_Ads_Remove_Ad_Group_Ads_Validate = 34,
    Google_Ads_Remove_Ad_Group_Criteria = 35,
    Google_Ads_Remove_Ad_Group_Criteria_Validate = 36,
    Google_Ads_Remove_Campaign_Criteria = 37,
    Google_Ads_Remove_Campaign_Criteria_Validate = 38,
    Google_Ads_Customers_Create_Client = 39,
    Google_Ads_Manager_Links_Link = 40,
    Google_Ads_Manager_Links_Link_Validate = 41,
    Google_Ads_Manager_Links_Lookup = 42,
}
Shape :: enum u8 {Invalid, Empty, Search, Customer, Customer_JSON, Target_Account, Report, AdMob_List, AdMob_Report, Property, Property_JSON, Site_JSON, Inspect, Campaign, Removal, Ad_Unit, Client, Link, Lookup}
Field :: enum u8 {Invalid, Customer_Id, Query, Request_Json, Target_Account, Metric, Dimension, Date_Range, Api_Version, Property, Site, Name, Budget_Micros, Resource_Name, App, Manager_Customer_Id, Currency_Code, Time_Zone, Client_Customer_Id}
Fields :: [Field]string
Empty :: struct {}
Search :: struct {customer_id, query: string}
Customer :: struct {customer_id: string}
Customer_JSON :: struct {customer_id, request_json: string}
Target_Account :: struct {target_account: string}
Report :: struct {target_account, metric, dimension, date_range: string}
AdMob_List :: struct {target_account, api_version: string}
AdMob_Report :: struct {target_account, request_json, api_version: string}
Property :: struct {property: string}
Property_JSON :: struct {property, request_json: string}
Site_JSON :: struct {site, request_json: string}
Inspect :: struct {request_json: string}
Campaign :: struct {customer_id, name, budget_micros: string}
Removal :: struct {customer_id, resource_name: string}
Ad_Unit :: struct {target_account, app, name: string}
Client :: struct {manager_customer_id, name, currency_code, time_zone: string}
Link :: struct {manager_customer_id, client_customer_id: string}
Lookup :: struct {manager_customer_id, client_customer_id, resource_name: string}
Operands :: union {
    Empty, Search, Customer, Customer_JSON, Target_Account, Report, AdMob_List, AdMob_Report, Property, Property_JSON, Site_JSON, Inspect, Campaign, Removal, Ad_Unit, Client, Link, Lookup,
}
Row :: struct {
    id: ID,
    name, qualified: string,
    product: Product,
    role: Role,
    effect: Effect,
    shape: Shape,
    authority, api_version, path: string,
    method: Method,
    bounds: Bounds,
    syntax, example, help: string,
}
BASE :: "noko connector " + FAMILY + " "
QUALIFIED :: "noko.connector." + FAMILY + "."
ROWS :: #partial [ID]Row{

    .Google_Ads_Accessible_Customers = {.Google_Ads_Accessible_Customers, "google-ads.accessible-customers", QUALIFIED + "google-ads.accessible-customers", .Ads, .Reader, .Read, .Empty, "googleads.googleapis.com", "v25", "/v25/customers:listAccessibleCustomers", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.accessible-customers --account ALIAS --grant google-ads.accessible-customers --related-grant google-ads.accessible-customers@DEVELOPER_ALIAS", BASE + "google-ads.accessible-customers --account demo --grant google-ads.accessible-customers --related-grant google-ads.accessible-customers@developer", "Read the bounded provider JSON response."},
    .Google_Ads_Search = {.Google_Ads_Search, "google-ads.search", QUALIFIED + "google-ads.search", .Ads, .Reader, .Read, .Search, "googleads.googleapis.com", "v25", "googleAds:search", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.search --account ALIAS --grant google-ads.search --customer-id CUSTOMER_ID --query QUERY --related-grant google-ads.search@DEVELOPER_ALIAS", BASE + "google-ads.search --account demo --grant google-ads.search --customer-id 123 --query 'SELECT campaign.id FROM campaign' --related-grant google-ads.search@developer", "Read the bounded provider JSON response."},
    .Google_Ads_Agency_Search = {.Google_Ads_Agency_Search, "google-ads.agency-search", QUALIFIED + "google-ads.agency-search", .Ads, .Reader, .Read, .Customer, "googleads.googleapis.com", "v25", "googleAds:search", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.agency-search --account ALIAS --grant google-ads.agency-search --customer-id CUSTOMER_ID --related-grant google-ads.agency-search@DEVELOPER_ALIAS", BASE + "google-ads.agency-search --account demo --grant google-ads.agency-search --customer-id 123 --related-grant google-ads.agency-search@developer", "Read the bounded provider JSON response."},
    .Google_Ads_Keyword_Ideas = {.Google_Ads_Keyword_Ideas, "google-ads.keyword-ideas", QUALIFIED + "google-ads.keyword-ideas", .Ads, .Reader, .Read, .Customer_JSON, "googleads.googleapis.com", "v25", ":generateKeywordIdeas", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.keyword-ideas --account ALIAS --grant google-ads.keyword-ideas --customer-id CUSTOMER_ID --request-json REQUEST_JSON --related-grant google-ads.keyword-ideas@DEVELOPER_ALIAS", BASE + "google-ads.keyword-ideas --account demo --grant google-ads.keyword-ideas --customer-id 123 --request-json '{}' --related-grant google-ads.keyword-ideas@developer", "Read the bounded provider JSON response."},
    .Adsense_Accounts = {.Adsense_Accounts, "adsense.accounts", QUALIFIED + "adsense.accounts", .AdSense, .Reader, .Read, .Empty, "adsense.googleapis.com", "v2", "/v2/accounts", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "adsense.accounts --account ALIAS --grant adsense.accounts", BASE + "adsense.accounts --account demo --grant adsense.accounts", "Read the bounded provider JSON response."},
    .Adsense_Sites = {.Adsense_Sites, "adsense.sites", QUALIFIED + "adsense.sites", .AdSense, .Reader, .Read, .Target_Account, "adsense.googleapis.com", "v2", "sites", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "adsense.sites --account ALIAS --grant adsense.sites --target-account TARGET_ACCOUNT", BASE + "adsense.sites --account demo --grant adsense.sites --target-account pub-1", "Read the bounded provider JSON response."},
    .Adsense_Ad_Clients = {.Adsense_Ad_Clients, "adsense.ad-clients", QUALIFIED + "adsense.ad-clients", .AdSense, .Reader, .Read, .Target_Account, "adsense.googleapis.com", "v2", "adclients", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "adsense.ad-clients --account ALIAS --grant adsense.ad-clients --target-account TARGET_ACCOUNT", BASE + "adsense.ad-clients --account demo --grant adsense.ad-clients --target-account pub-1", "Read the bounded provider JSON response."},
    .Adsense_Payments = {.Adsense_Payments, "adsense.payments", QUALIFIED + "adsense.payments", .AdSense, .Reader, .Read, .Target_Account, "adsense.googleapis.com", "v2", "payments", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "adsense.payments --account ALIAS --grant adsense.payments --target-account TARGET_ACCOUNT", BASE + "adsense.payments --account demo --grant adsense.payments --target-account pub-1", "Read the bounded provider JSON response."},
    .Adsense_Policy_Issues = {.Adsense_Policy_Issues, "adsense.policy-issues", QUALIFIED + "adsense.policy-issues", .AdSense, .Reader, .Read, .Target_Account, "adsense.googleapis.com", "v2", "policyIssues", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "adsense.policy-issues --account ALIAS --grant adsense.policy-issues --target-account TARGET_ACCOUNT", BASE + "adsense.policy-issues --account demo --grant adsense.policy-issues --target-account pub-1", "Read the bounded provider JSON response."},
    .Adsense_Report = {.Adsense_Report, "adsense.report", QUALIFIED + "adsense.report", .AdSense, .Reader, .Read, .Report, "adsense.googleapis.com", "v2", "reports:generate", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "adsense.report --account ALIAS --grant adsense.report --target-account TARGET_ACCOUNT --metric METRIC [--dimension DIMENSION] [--date-range DATE_RANGE]", BASE + "adsense.report --account demo --grant adsense.report --target-account pub-1 --metric ESTIMATED_EARNINGS", "Read the bounded provider JSON response."},
    .Admob_Accounts = {.Admob_Accounts, "admob.accounts", QUALIFIED + "admob.accounts", .AdMob, .Reader, .Read, .Empty, "admob.googleapis.com", "v1", "/v1/accounts", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "admob.accounts --account ALIAS --grant admob.accounts", BASE + "admob.accounts --account demo --grant admob.accounts", "Read the bounded provider JSON response."},
    .Admob_Apps = {.Admob_Apps, "admob.apps", QUALIFIED + "admob.apps", .AdMob, .Reader, .Read, .AdMob_List, "admob.googleapis.com", "v1", "apps", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "admob.apps --account ALIAS --grant admob.apps --target-account TARGET_ACCOUNT [--api-version API_VERSION]", BASE + "admob.apps --account demo --grant admob.apps --target-account pub-1", "Read the bounded provider JSON response."},
    .Admob_Adunits = {.Admob_Adunits, "admob.adunits", QUALIFIED + "admob.adunits", .AdMob, .Reader, .Read, .AdMob_List, "admob.googleapis.com", "v1", "adUnits", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "admob.adunits --account ALIAS --grant admob.adunits --target-account TARGET_ACCOUNT [--api-version API_VERSION]", BASE + "admob.adunits --account demo --grant admob.adunits --target-account pub-1", "Read the bounded provider JSON response."},
    .Admob_Mediation_Groups = {.Admob_Mediation_Groups, "admob.mediation-groups", QUALIFIED + "admob.mediation-groups", .AdMob, .Reader, .Read, .AdMob_List, "admob.googleapis.com", "v1", "mediationGroups", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "admob.mediation-groups --account ALIAS --grant admob.mediation-groups --target-account TARGET_ACCOUNT [--api-version API_VERSION]", BASE + "admob.mediation-groups --account demo --grant admob.mediation-groups --target-account pub-1", "Read the bounded provider JSON response."},
    .Admob_Ad_Sources = {.Admob_Ad_Sources, "admob.ad-sources", QUALIFIED + "admob.ad-sources", .AdMob, .Reader, .Read, .AdMob_List, "admob.googleapis.com", "v1", "adSources", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "admob.ad-sources --account ALIAS --grant admob.ad-sources --target-account TARGET_ACCOUNT [--api-version API_VERSION]", BASE + "admob.ad-sources --account demo --grant admob.ad-sources --target-account pub-1", "Read the bounded provider JSON response."},
    .Admob_Network_Report = {.Admob_Network_Report, "admob.network-report", QUALIFIED + "admob.network-report", .AdMob, .Reader, .Read, .AdMob_Report, "admob.googleapis.com", "v1", "networkReport:generate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "admob.network-report --account ALIAS --grant admob.network-report --target-account TARGET_ACCOUNT --request-json REQUEST_JSON [--api-version API_VERSION]", BASE + "admob.network-report --account demo --grant admob.network-report --target-account pub-1 --request-json '{}'", "Read the bounded provider JSON response."},
    .Admob_Mediation_Report = {.Admob_Mediation_Report, "admob.mediation-report", QUALIFIED + "admob.mediation-report", .AdMob, .Reader, .Read, .AdMob_Report, "admob.googleapis.com", "v1", "mediationReport:generate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "admob.mediation-report --account ALIAS --grant admob.mediation-report --target-account TARGET_ACCOUNT --request-json REQUEST_JSON [--api-version API_VERSION]", BASE + "admob.mediation-report --account demo --grant admob.mediation-report --target-account pub-1 --request-json '{}'", "Read the bounded provider JSON response."},
    .Analytics_Data_Metadata = {.Analytics_Data_Metadata, "analytics-data.metadata", QUALIFIED + "analytics-data.metadata", .Analytics_Data, .Reader, .Read, .Property, "analyticsdata.googleapis.com", "v1beta", "metadata", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "analytics-data.metadata --account ALIAS --grant analytics-data.metadata --property PROPERTY", BASE + "analytics-data.metadata --account demo --grant analytics-data.metadata --property 123", "Read the bounded provider JSON response."},
    .Analytics_Data_Run_Report = {.Analytics_Data_Run_Report, "analytics-data.run-report", QUALIFIED + "analytics-data.run-report", .Analytics_Data, .Reader, .Read, .Property_JSON, "analyticsdata.googleapis.com", "v1beta", ":runReport", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "analytics-data.run-report --account ALIAS --grant analytics-data.run-report --property PROPERTY --request-json REQUEST_JSON", BASE + "analytics-data.run-report --account demo --grant analytics-data.run-report --property 123 --request-json '{}'", "Read the bounded provider JSON response."},
    .Analytics_Data_Check_Compatibility = {.Analytics_Data_Check_Compatibility, "analytics-data.check-compatibility", QUALIFIED + "analytics-data.check-compatibility", .Analytics_Data, .Reader, .Read, .Property_JSON, "analyticsdata.googleapis.com", "v1beta", ":checkCompatibility", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "analytics-data.check-compatibility --account ALIAS --grant analytics-data.check-compatibility --property PROPERTY --request-json REQUEST_JSON", BASE + "analytics-data.check-compatibility --account demo --grant analytics-data.check-compatibility --property 123 --request-json '{}'", "Read the bounded provider JSON response."},
    .Search_Console_Sites = {.Search_Console_Sites, "search-console.sites", QUALIFIED + "search-console.sites", .Search_Console, .Reader, .Read, .Empty, "www.googleapis.com", "v3", "/webmasters/v3/sites", .GET, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "search-console.sites --account ALIAS --grant search-console.sites", BASE + "search-console.sites --account demo --grant search-console.sites", "Read the bounded provider JSON response."},
    .Search_Console_Search_Analytics = {.Search_Console_Search_Analytics, "search-console.search-analytics", QUALIFIED + "search-console.search-analytics", .Search_Console, .Reader, .Read, .Site_JSON, "www.googleapis.com", "v3", "searchAnalytics/query", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "search-console.search-analytics --account ALIAS --grant search-console.search-analytics --site SITE --request-json REQUEST_JSON", BASE + "search-console.search-analytics --account demo --grant search-console.search-analytics --site https://example.test/ --request-json '{}'", "Read the bounded provider JSON response."},
    .Search_Console_Inspect = {.Search_Console_Inspect, "search-console.inspect", QUALIFIED + "search-console.inspect", .Search_Console, .Reader, .Read, .Inspect, "searchconsole.googleapis.com", "v1", "/v1/urlInspection/index:inspect", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "search-console.inspect --account ALIAS --grant search-console.inspect --request-json REQUEST_JSON", BASE + "search-console.inspect --account demo --grant search-console.inspect --request-json '{\"siteUrl\":\"https://example.test/\",\"inspectionUrl\":\"https://example.test/page\"}'", "Read the bounded provider JSON response."},
    .Google_Ads_Campaigns_Create = {.Google_Ads_Campaigns_Create, "google-ads.campaigns.create", QUALIFIED + "google-ads.campaigns.create", .Ads, .Writer, .Write, .Campaign, "googleads.googleapis.com", "v25", "googleAds:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.campaigns.create --account ALIAS --grant google-ads.campaigns.create --customer-id CUSTOMER_ID --name NAME --budget-micros BUDGET_MICROS --allow-paid --related-grant google-ads.campaigns.create@DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-customer-id CUSTOMER_ID)", BASE + "google-ads.campaigns.create --account demo --grant google-ads.campaigns.create --customer-id 123 --name paused --budget-micros 123 --allow-paid --related-grant google-ads.campaigns.create@developer --plan", "Preview, apply or inspect a private receipt."},
    .Google_Ads_Campaigns_Create_Validate = {.Google_Ads_Campaigns_Create_Validate, "google-ads.campaigns.create.validate", QUALIFIED + "google-ads.campaigns.create.validate", .Ads, .Writer, .Validate, .Campaign, "googleads.googleapis.com", "v25", "googleAds:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.campaigns.create.validate --account ALIAS --grant google-ads.campaigns.create.validate --customer-id CUSTOMER_ID --name NAME --budget-micros BUDGET_MICROS --related-grant google-ads.campaigns.create.validate@DEVELOPER_ALIAS", BASE + "google-ads.campaigns.create.validate --account demo --grant google-ads.campaigns.create.validate --customer-id 123 --name paused --budget-micros 123 --related-grant google-ads.campaigns.create.validate@developer", "Validate only with provider."},
    .Admob_Adunits_Create_Native_Plan = {.Admob_Adunits_Create_Native_Plan, "admob.adunits.create-native.plan", QUALIFIED + "admob.adunits.create-native.plan", .AdMob, .Writer, .Local_Plan, .Ad_Unit, "", "v1", "", .None, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "admob.adunits.create-native.plan --account ALIAS --grant admob.adunits.create-native.plan --target-account TARGET_ACCOUNT --app APP --name NAME", BASE + "admob.adunits.create-native.plan --account demo --grant admob.adunits.create-native.plan --target-account pub-1 --app app-1 --name native", "Produce a local plan."},
    .Google_Ads_Remove_Campaigns = {.Google_Ads_Remove_Campaigns, "google-ads.remove.campaigns", QUALIFIED + "google-ads.remove.campaigns", .Ads, .Deleter, .Delete, .Removal, "googleads.googleapis.com", "v25", "campaigns:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.campaigns --account ALIAS --grant google-ads.remove.campaigns --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.campaigns@DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-customer-id CUSTOMER_ID --confirm-resource-name RESOURCE_NAME)", BASE + "google-ads.remove.campaigns --account demo --grant google-ads.remove.campaigns --customer-id 123 --resource-name customers/123/campaigns/45 --related-grant google-ads.remove.campaigns@developer --plan", "Preview, remove or inspect a private receipt."},
    .Google_Ads_Remove_Campaigns_Validate = {.Google_Ads_Remove_Campaigns_Validate, "google-ads.remove.campaigns.validate", QUALIFIED + "google-ads.remove.campaigns.validate", .Ads, .Deleter, .Validate, .Removal, "googleads.googleapis.com", "v25", "campaigns:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.campaigns.validate --account ALIAS --grant google-ads.remove.campaigns.validate --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.campaigns.validate@DEVELOPER_ALIAS", BASE + "google-ads.remove.campaigns.validate --account demo --grant google-ads.remove.campaigns.validate --customer-id 123 --resource-name customers/123/campaigns/45 --related-grant google-ads.remove.campaigns.validate@developer", "Validate only with provider."},
    .Google_Ads_Remove_Campaign_Budgets = {.Google_Ads_Remove_Campaign_Budgets, "google-ads.remove.campaign-budgets", QUALIFIED + "google-ads.remove.campaign-budgets", .Ads, .Deleter, .Delete, .Removal, "googleads.googleapis.com", "v25", "campaignBudgets:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.campaign-budgets --account ALIAS --grant google-ads.remove.campaign-budgets --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.campaign-budgets@DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-customer-id CUSTOMER_ID --confirm-resource-name RESOURCE_NAME)", BASE + "google-ads.remove.campaign-budgets --account demo --grant google-ads.remove.campaign-budgets --customer-id 123 --resource-name customers/123/campaignBudgets/45 --related-grant google-ads.remove.campaign-budgets@developer --plan", "Preview, remove or inspect a private receipt."},
    .Google_Ads_Remove_Campaign_Budgets_Validate = {.Google_Ads_Remove_Campaign_Budgets_Validate, "google-ads.remove.campaign-budgets.validate", QUALIFIED + "google-ads.remove.campaign-budgets.validate", .Ads, .Deleter, .Validate, .Removal, "googleads.googleapis.com", "v25", "campaignBudgets:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.campaign-budgets.validate --account ALIAS --grant google-ads.remove.campaign-budgets.validate --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.campaign-budgets.validate@DEVELOPER_ALIAS", BASE + "google-ads.remove.campaign-budgets.validate --account demo --grant google-ads.remove.campaign-budgets.validate --customer-id 123 --resource-name customers/123/campaignBudgets/45 --related-grant google-ads.remove.campaign-budgets.validate@developer", "Validate only with provider."},
    .Google_Ads_Remove_Ad_Groups = {.Google_Ads_Remove_Ad_Groups, "google-ads.remove.ad-groups", QUALIFIED + "google-ads.remove.ad-groups", .Ads, .Deleter, .Delete, .Removal, "googleads.googleapis.com", "v25", "adGroups:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.ad-groups --account ALIAS --grant google-ads.remove.ad-groups --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.ad-groups@DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-customer-id CUSTOMER_ID --confirm-resource-name RESOURCE_NAME)", BASE + "google-ads.remove.ad-groups --account demo --grant google-ads.remove.ad-groups --customer-id 123 --resource-name customers/123/adGroups/45 --related-grant google-ads.remove.ad-groups@developer --plan", "Preview, remove or inspect a private receipt."},
    .Google_Ads_Remove_Ad_Groups_Validate = {.Google_Ads_Remove_Ad_Groups_Validate, "google-ads.remove.ad-groups.validate", QUALIFIED + "google-ads.remove.ad-groups.validate", .Ads, .Deleter, .Validate, .Removal, "googleads.googleapis.com", "v25", "adGroups:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.ad-groups.validate --account ALIAS --grant google-ads.remove.ad-groups.validate --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.ad-groups.validate@DEVELOPER_ALIAS", BASE + "google-ads.remove.ad-groups.validate --account demo --grant google-ads.remove.ad-groups.validate --customer-id 123 --resource-name customers/123/adGroups/45 --related-grant google-ads.remove.ad-groups.validate@developer", "Validate only with provider."},
    .Google_Ads_Remove_Ad_Group_Ads = {.Google_Ads_Remove_Ad_Group_Ads, "google-ads.remove.ad-group-ads", QUALIFIED + "google-ads.remove.ad-group-ads", .Ads, .Deleter, .Delete, .Removal, "googleads.googleapis.com", "v25", "adGroupAds:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.ad-group-ads --account ALIAS --grant google-ads.remove.ad-group-ads --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.ad-group-ads@DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-customer-id CUSTOMER_ID --confirm-resource-name RESOURCE_NAME)", BASE + "google-ads.remove.ad-group-ads --account demo --grant google-ads.remove.ad-group-ads --customer-id 123 --resource-name customers/123/adGroupAds/45~67 --related-grant google-ads.remove.ad-group-ads@developer --plan", "Preview, remove or inspect a private receipt."},
    .Google_Ads_Remove_Ad_Group_Ads_Validate = {.Google_Ads_Remove_Ad_Group_Ads_Validate, "google-ads.remove.ad-group-ads.validate", QUALIFIED + "google-ads.remove.ad-group-ads.validate", .Ads, .Deleter, .Validate, .Removal, "googleads.googleapis.com", "v25", "adGroupAds:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.ad-group-ads.validate --account ALIAS --grant google-ads.remove.ad-group-ads.validate --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.ad-group-ads.validate@DEVELOPER_ALIAS", BASE + "google-ads.remove.ad-group-ads.validate --account demo --grant google-ads.remove.ad-group-ads.validate --customer-id 123 --resource-name customers/123/adGroupAds/45~67 --related-grant google-ads.remove.ad-group-ads.validate@developer", "Validate only with provider."},
    .Google_Ads_Remove_Ad_Group_Criteria = {.Google_Ads_Remove_Ad_Group_Criteria, "google-ads.remove.ad-group-criteria", QUALIFIED + "google-ads.remove.ad-group-criteria", .Ads, .Deleter, .Delete, .Removal, "googleads.googleapis.com", "v25", "adGroupCriteria:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.ad-group-criteria --account ALIAS --grant google-ads.remove.ad-group-criteria --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.ad-group-criteria@DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-customer-id CUSTOMER_ID --confirm-resource-name RESOURCE_NAME)", BASE + "google-ads.remove.ad-group-criteria --account demo --grant google-ads.remove.ad-group-criteria --customer-id 123 --resource-name customers/123/adGroupCriteria/45~67 --related-grant google-ads.remove.ad-group-criteria@developer --plan", "Preview, remove or inspect a private receipt."},
    .Google_Ads_Remove_Ad_Group_Criteria_Validate = {.Google_Ads_Remove_Ad_Group_Criteria_Validate, "google-ads.remove.ad-group-criteria.validate", QUALIFIED + "google-ads.remove.ad-group-criteria.validate", .Ads, .Deleter, .Validate, .Removal, "googleads.googleapis.com", "v25", "adGroupCriteria:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.ad-group-criteria.validate --account ALIAS --grant google-ads.remove.ad-group-criteria.validate --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.ad-group-criteria.validate@DEVELOPER_ALIAS", BASE + "google-ads.remove.ad-group-criteria.validate --account demo --grant google-ads.remove.ad-group-criteria.validate --customer-id 123 --resource-name customers/123/adGroupCriteria/45~67 --related-grant google-ads.remove.ad-group-criteria.validate@developer", "Validate only with provider."},
    .Google_Ads_Remove_Campaign_Criteria = {.Google_Ads_Remove_Campaign_Criteria, "google-ads.remove.campaign-criteria", QUALIFIED + "google-ads.remove.campaign-criteria", .Ads, .Deleter, .Delete, .Removal, "googleads.googleapis.com", "v25", "campaignCriteria:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.campaign-criteria --account ALIAS --grant google-ads.remove.campaign-criteria --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.campaign-criteria@DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-customer-id CUSTOMER_ID --confirm-resource-name RESOURCE_NAME)", BASE + "google-ads.remove.campaign-criteria --account demo --grant google-ads.remove.campaign-criteria --customer-id 123 --resource-name customers/123/campaignCriteria/45~67 --related-grant google-ads.remove.campaign-criteria@developer --plan", "Preview, remove or inspect a private receipt."},
    .Google_Ads_Remove_Campaign_Criteria_Validate = {.Google_Ads_Remove_Campaign_Criteria_Validate, "google-ads.remove.campaign-criteria.validate", QUALIFIED + "google-ads.remove.campaign-criteria.validate", .Ads, .Deleter, .Validate, .Removal, "googleads.googleapis.com", "v25", "campaignCriteria:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.remove.campaign-criteria.validate --account ALIAS --grant google-ads.remove.campaign-criteria.validate --customer-id CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.remove.campaign-criteria.validate@DEVELOPER_ALIAS", BASE + "google-ads.remove.campaign-criteria.validate --account demo --grant google-ads.remove.campaign-criteria.validate --customer-id 123 --resource-name customers/123/campaignCriteria/45~67 --related-grant google-ads.remove.campaign-criteria.validate@developer", "Validate only with provider."},
    .Google_Ads_Customers_Create_Client = {.Google_Ads_Customers_Create_Client, "google-ads.customers.create-client", QUALIFIED + "google-ads.customers.create-client", .Ads, .Admin, .Write, .Client, "googleads.googleapis.com", "v25", ":createCustomerClient", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.customers.create-client --account ALIAS --grant google-ads.customers.create-client --manager-customer-id MANAGER_CUSTOMER_ID --name NAME --currency-code CURRENCY_CODE --time-zone TIME_ZONE --related-grant google-ads.customers.create-client@DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-manager-customer-id MANAGER_CUSTOMER_ID)", BASE + "google-ads.customers.create-client --account demo --grant google-ads.customers.create-client --manager-customer-id 123 --name client --currency-code USD --time-zone Asia/Tokyo --related-grant google-ads.customers.create-client@developer --plan", "Preview, apply or inspect a private receipt."},
    .Google_Ads_Manager_Links_Link = {.Google_Ads_Manager_Links_Link, "google-ads.manager-links.link", QUALIFIED + "google-ads.manager-links.link", .Ads, .Admin, .Write, .Link, "googleads.googleapis.com", "v25", "customerClientLinks:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 3, 120}, BASE + "google-ads.manager-links.link --account ALIAS --grant google-ads.manager-links.link --manager-customer-id MANAGER_CUSTOMER_ID --client-customer-id CLIENT_CUSTOMER_ID --reader-account ALIAS --reader-grant google-ads.manager-links.lookup --related-grant google-ads.manager-links.link@CLIENT_ALIAS --related-grant google-ads.manager-links.link@DEVELOPER_ALIAS --related-grant google-ads.manager-links.lookup@LOOKUP_DEVELOPER_ALIAS (--plan | --offline-plan | --apply ID --confirm DIGEST --confirm-manager-customer-id MANAGER_CUSTOMER_ID --confirm-client-customer-id CLIENT_CUSTOMER_ID)", BASE + "google-ads.manager-links.link --account demo --grant google-ads.manager-links.link --manager-customer-id 123 --client-customer-id 456 --reader-account reader --reader-grant google-ads.manager-links.lookup --related-grant google-ads.manager-links.link@client --related-grant google-ads.manager-links.link@developer --related-grant google-ads.manager-links.lookup@reader-dev --plan", "Preview, apply or inspect a private receipt."},
    .Google_Ads_Manager_Links_Link_Validate = {.Google_Ads_Manager_Links_Link_Validate, "google-ads.manager-links.link.validate", QUALIFIED + "google-ads.manager-links.link.validate", .Ads, .Admin, .Validate, .Link, "googleads.googleapis.com", "v25", "customerClientLinks:mutate", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 3, 120}, BASE + "google-ads.manager-links.link.validate --account ALIAS --grant google-ads.manager-links.link.validate --manager-customer-id MANAGER_CUSTOMER_ID --client-customer-id CLIENT_CUSTOMER_ID --reader-account ALIAS --reader-grant google-ads.manager-links.lookup --related-grant google-ads.manager-links.link.validate@CLIENT_ALIAS --related-grant google-ads.manager-links.link.validate@DEVELOPER_ALIAS --related-grant google-ads.manager-links.lookup@LOOKUP_DEVELOPER_ALIAS", BASE + "google-ads.manager-links.link.validate --account demo --grant google-ads.manager-links.link.validate --manager-customer-id 123 --client-customer-id 456 --reader-account reader --reader-grant google-ads.manager-links.lookup --related-grant google-ads.manager-links.link.validate@client --related-grant google-ads.manager-links.link.validate@developer --related-grant google-ads.manager-links.lookup@reader-dev", "Validate only with provider."},
    .Google_Ads_Manager_Links_Lookup = {.Google_Ads_Manager_Links_Lookup, "google-ads.manager-links.lookup", QUALIFIED + "google-ads.manager-links.lookup", .Ads, .Reader, .Read, .Lookup, "googleads.googleapis.com", "v25", "googleAds:search", .POST, {REQUEST_BYTES, RESPONSE_BYTES, 1, 120}, BASE + "google-ads.manager-links.lookup --account ALIAS --grant google-ads.manager-links.lookup --manager-customer-id MANAGER_CUSTOMER_ID --client-customer-id CLIENT_CUSTOMER_ID --resource-name RESOURCE_NAME --related-grant google-ads.manager-links.lookup@DEVELOPER_ALIAS", BASE + "google-ads.manager-links.lookup --account demo --grant google-ads.manager-links.lookup --manager-customer-id 123 --client-customer-id 456 --resource-name customers/123/customerClientLinks/456~7 --related-grant google-ads.manager-links.lookup@developer", "Read the bounded provider JSON response."},
}

resolve :: proc "contextless" (name: string) -> ID {
    if name == "" {return .Invalid}
    for row in ROWS {
        if row.name == name {return row.id}
    }
    return .Invalid
}

get :: proc "contextless" (id: ID) -> Row {
    if u16(id) >= len(ROWS) {return {}}
    rows := ROWS
    return rows[id]
}

effects :: proc "contextless" (row: Row) -> bool {
    return row.effect == .Write || row.effect == .Delete
}

saved :: proc "contextless" (row: Row) -> bool {
    return row.id != .Invalid && row.effect != .Local_Plan
}

field_name :: proc "contextless" (field: Field) -> string {
    switch field {
    case .Invalid: return ""
    case .Customer_Id: return "customer-id"
    case .Query: return "query"
    case .Request_Json: return "request-json"
    case .Target_Account: return "target-account"
    case .Metric: return "metric"
    case .Dimension: return "dimension"
    case .Date_Range: return "date-range"
    case .Api_Version: return "api-version"
    case .Property: return "property"
    case .Site: return "site"
    case .Name: return "name"
    case .Budget_Micros: return "budget-micros"
    case .Resource_Name: return "resource-name"
    case .App: return "app"
    case .Manager_Customer_Id: return "manager-customer-id"
    case .Currency_Code: return "currency-code"
    case .Time_Zone: return "time-zone"
    case .Client_Customer_Id: return "client-customer-id"
    }
    return ""
}

make_operands :: proc(id: ID, fields: Fields) -> (Operands, bool) {
    value: Operands
    switch get(id).shape {
    case .Invalid: return {}, false
    case .Empty: value = Empty{}
    case .Search: value = Search{fields[.Customer_Id], fields[.Query]}
    case .Customer: value = Customer{fields[.Customer_Id]}
    case .Customer_JSON: value = Customer_JSON{fields[.Customer_Id], fields[.Request_Json]}
    case .Target_Account: value = Target_Account{fields[.Target_Account]}
    case .Report: value = Report{fields[.Target_Account], fields[.Metric], fields[.Dimension], fields[.Date_Range]}
    case .AdMob_List: value = AdMob_List{fields[.Target_Account], fields[.Api_Version]}
    case .AdMob_Report: value = AdMob_Report{fields[.Target_Account], fields[.Request_Json], fields[.Api_Version]}
    case .Property: value = Property{fields[.Property]}
    case .Property_JSON: value = Property_JSON{fields[.Property], fields[.Request_Json]}
    case .Site_JSON: value = Site_JSON{fields[.Site], fields[.Request_Json]}
    case .Inspect: value = Inspect{fields[.Request_Json]}
    case .Campaign: value = Campaign{fields[.Customer_Id], fields[.Name], fields[.Budget_Micros]}
    case .Removal: value = Removal{fields[.Customer_Id], fields[.Resource_Name]}
    case .Ad_Unit: value = Ad_Unit{fields[.Target_Account], fields[.App], fields[.Name]}
    case .Client: value = Client{fields[.Manager_Customer_Id], fields[.Name], fields[.Currency_Code], fields[.Time_Zone]}
    case .Link: value = Link{fields[.Manager_Customer_Id], fields[.Client_Customer_Id]}
    case .Lookup: value = Lookup{fields[.Manager_Customer_Id], fields[.Client_Customer_Id], fields[.Resource_Name]}
    }
    if unpack(value) != fields || validate(id, value) != .Valid {return {}, false}
    return value, true
}
unpack :: proc "contextless" (operands: Operands) -> Fields {
    fields: Fields
    switch value in operands {
    case Empty:
    case Search:
        fields[.Customer_Id] = value.customer_id
        fields[.Query] = value.query
    case Customer:
        fields[.Customer_Id] = value.customer_id
    case Customer_JSON:
        fields[.Customer_Id] = value.customer_id
        fields[.Request_Json] = value.request_json
    case Target_Account:
        fields[.Target_Account] = value.target_account
    case Report:
        fields[.Target_Account] = value.target_account
        fields[.Metric] = value.metric
        fields[.Dimension] = value.dimension
        fields[.Date_Range] = value.date_range
    case AdMob_List:
        fields[.Target_Account] = value.target_account
        fields[.Api_Version] = value.api_version
    case AdMob_Report:
        fields[.Target_Account] = value.target_account
        fields[.Request_Json] = value.request_json
        fields[.Api_Version] = value.api_version
    case Property:
        fields[.Property] = value.property
    case Property_JSON:
        fields[.Property] = value.property
        fields[.Request_Json] = value.request_json
    case Site_JSON:
        fields[.Site] = value.site
        fields[.Request_Json] = value.request_json
    case Inspect:
        fields[.Request_Json] = value.request_json
    case Campaign:
        fields[.Customer_Id] = value.customer_id
        fields[.Name] = value.name
        fields[.Budget_Micros] = value.budget_micros
    case Removal:
        fields[.Customer_Id] = value.customer_id
        fields[.Resource_Name] = value.resource_name
    case Ad_Unit:
        fields[.Target_Account] = value.target_account
        fields[.App] = value.app
        fields[.Name] = value.name
    case Client:
        fields[.Manager_Customer_Id] = value.manager_customer_id
        fields[.Name] = value.name
        fields[.Currency_Code] = value.currency_code
        fields[.Time_Zone] = value.time_zone
    case Link:
        fields[.Manager_Customer_Id] = value.manager_customer_id
        fields[.Client_Customer_Id] = value.client_customer_id
    case Lookup:
        fields[.Manager_Customer_Id] = value.manager_customer_id
        fields[.Client_Customer_Id] = value.client_customer_id
        fields[.Resource_Name] = value.resource_name
    }
    return fields
}
decimal :: proc "contextless" (value: string) -> bool {
	if len(value) == 0 || len(value) > ID_BYTES {return false}
	for b in transmute([]u8)value {
		if b < '0' || b > '9' {return false}
	}
	return true
}

text_ok :: proc(value: string, limit: int) -> bool {
	return len(value) <= limit && strings.trim_space(value) != "" &&
		utf8.valid_string(value) && strings.index_byte(value, 0) == -1
}

segment :: proc(value: string) -> bool {
	return text_ok(value, ID_BYTES) && value != "." && value != ".." && !strings.contains_any(value, "/\\")
}

api_version_ok :: proc "contextless" (value: string) -> bool {
	return value == "" || value == "v1" || value == "v1beta"
}

budget :: proc(text: string) -> (u64, bool) {
	if !decimal(text) {return 0, false}
	n, ok := strconv.parse_u64(text, 10)
	return n, ok && n >= 1 && n <= BUDGET_MAX
}

resource_matches :: proc(resource, customer, collection: string, compound := false) -> bool {
	if len(resource) > ID_BYTES {return false}
	head, tail, ok := split_once(resource, "/")
	if !ok || head != "customers" {return false}
	head, tail, ok = split_once(tail, "/")
	if !ok || head != customer {return false}
	head, tail, ok = split_once(tail, "/")
	if !ok || head != collection {return false}
	if !compound {return decimal(tail)}
	left, right, paired := split_once(tail, "~")
	return paired && decimal(left) && decimal(right)
}

removal_collection :: proc(id: ID) -> (string, bool) {
	path := get(id).path
	name, _, ok := split_once(path, ":")
	return name, ok && (name == "adGroupAds" || name == "adGroupCriteria" || name == "campaignCriteria")
}

link_resource :: proc(resource, manager, client: string) -> (string, bool) {
	if !resource_matches(resource, manager, "customerClientLinks", true) {return "", false}
	at := strings.last_index_byte(resource, '/')
	left, id, _ := split_once(resource[at+1:], "~")
	return id, left == client
}

validate :: proc(id: ID, operands: Operands) -> Diagnostic {
	row := get(id)
	ok: bool
	switch v in operands {
	case Empty: ok = row.shape == .Empty
	case Search: ok = row.shape == .Search && decimal(v.customer_id) && text_ok(v.query, REQUEST_BYTES)
	case Customer: ok = row.shape == .Customer && decimal(v.customer_id)
	case Customer_JSON: ok = row.shape == .Customer_JSON && decimal(v.customer_id) && text_ok(v.request_json, REQUEST_BYTES)
	case Target_Account: ok = row.shape == .Target_Account && segment(v.target_account)
	case Report:
		ok = row.shape == .Report && segment(v.target_account) && text_ok(v.metric, ID_BYTES) &&
			(v.dimension == "" || text_ok(v.dimension, ID_BYTES)) && (v.date_range == "" || text_ok(v.date_range, ID_BYTES))
	case AdMob_List: ok = row.shape == .AdMob_List && segment(v.target_account) && api_version_ok(v.api_version)
	case AdMob_Report: ok = row.shape == .AdMob_Report && segment(v.target_account) && api_version_ok(v.api_version) && text_ok(v.request_json, REQUEST_BYTES)
	case Property: ok = row.shape == .Property && segment(v.property)
	case Property_JSON: ok = row.shape == .Property_JSON && segment(v.property) && text_ok(v.request_json, REQUEST_BYTES)
	case Site_JSON: ok = row.shape == .Site_JSON && text_ok(v.site, ID_BYTES) && text_ok(v.request_json, REQUEST_BYTES)
	case Inspect: ok = row.shape == .Inspect && text_ok(v.request_json, REQUEST_BYTES)
	case Campaign:
		_, money := budget(v.budget_micros)
		ok = row.shape == .Campaign && decimal(v.customer_id) && text_ok(v.name, ID_BYTES) && money
	case Removal:
		collection, compound := removal_collection(id)
		ok = row.shape == .Removal && decimal(v.customer_id) && resource_matches(v.resource_name, v.customer_id, collection, compound)
	case Ad_Unit: ok = row.shape == .Ad_Unit && segment(v.target_account) && segment(v.app) && text_ok(v.name, ID_BYTES)
	case Client:
		ok = row.shape == .Client && decimal(v.manager_customer_id) && text_ok(v.name, ID_BYTES) &&
			text_ok(v.currency_code, ID_BYTES) && text_ok(v.time_zone, ID_BYTES)
	case Link:
		ok = row.shape == .Link && decimal(v.manager_customer_id) && decimal(v.client_customer_id) &&
			v.manager_customer_id != v.client_customer_id &&
			len(v.manager_customer_id) + len(v.client_customer_id) <= ID_BYTES - 64
	case Lookup:
		_, resource_ok := link_resource(v.resource_name, v.manager_customer_id, v.client_customer_id)
		ok = row.shape == .Lookup && decimal(v.manager_customer_id) && decimal(v.client_customer_id) && resource_ok
	}
	return .Valid if ok else .Operand
}

@(private)
split_once :: proc(value, separator: string) -> (string, string, bool) {
    before, matched, after := strings.partition(value, separator)
    return before, after, matched != ""
}

LOOKUP_GRANT :: "google-ads.manager-links.lookup"

Rights :: struct {
	developer_account, client_account, reader_account, lookup_developer_account: string,
	paid: bool,
}

account_valid :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 64 {return false}
	for c, i in transmute([]u8)s {
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {continue}
		if i > 0 && (c == '_' || c == '-') {continue}
		return false
	}
	return true
}

rights_valid :: proc(row: Row, account: string, rights: Rights) -> bool {
	if row.id == .Invalid || !account_valid(account) || (row.shape == .Campaign && effects(row)) != rights.paid {return false}
	if row.product == .Ads {
		if !account_valid(rights.developer_account) || rights.developer_account == account {return false}
	} else if rights.developer_account != "" {return false}
	if row.shape == .Link {
		return account_valid(rights.client_account) && account_valid(rights.reader_account) && account_valid(rights.lookup_developer_account) &&
			rights.lookup_developer_account != account && rights.lookup_developer_account != rights.client_account &&
			rights.lookup_developer_account != rights.reader_account && rights.lookup_developer_account != rights.developer_account &&
			rights.client_account != account && rights.reader_account != account &&
			rights.client_account != rights.reader_account && rights.developer_account != rights.client_account &&
			rights.developer_account != rights.reader_account
	}
	return rights.client_account == "" && rights.reader_account == "" && rights.lookup_developer_account == ""
}

approval_valid :: proc(id, confirm: string) -> bool {
	if len(id) != 32 || len(confirm) != 64 {return false}
	for value in ([2]string{id, confirm}) {
		nonzero := false
		for c in transmute([]u8)value {
			if (c < '0' || c > '9') && (c < 'a' || c > 'f') {return false}
			nonzero |= c != '0'
		}
		if !nonzero {return false}
	}
	return true
}
