package metamarketing_spec

Alias :: struct {words: []string, id: ID}
ALIASES :: [?]Alias{
    {{"ads", "ad-accounts", "list"}, .Accounts_List},
    {{"ads", "ad-accounts", "get"}, .Accounts_Get},
    {{"ads", "campaigns", "list"}, .Campaigns_List},
    {{"ads", "campaigns", "get"}, .Campaigns_Get},
    {{"ads", "ad-sets", "list"}, .Ad_Sets_List},
    {{"ads", "ad-sets", "get"}, .Ad_Sets_Get},
    {{"ads", "ads", "list"}, .Ads_List},
    {{"ads", "ads", "get"}, .Ads_Get},
    {{"ads", "ad-creatives", "list"}, .Creatives_List},
    {{"ads", "ad-creatives", "get"}, .Creatives_Get},
    {{"ads", "insights", "read"}, .Insights},
    {{"graph", "get"}, .Graph_Get},
    {{"graph", "collect"}, .Graph_Collect},
    {{"graph", "post"}, .Graph_Post},
    {{"plan", "apply"}, .Plan_Apply},
    {{"ads", "campaigns", "delete"}, .Campaign_Delete},
    {{"ads", "ad-sets", "delete"}, .Ad_Set_Delete},
    {{"ads", "ads", "delete"}, .Ad_Delete},
    {{"ads", "ad-creatives", "delete"}, .Creative_Delete},
    {{"graph", "delete"}, .Generic_Delete},
}
