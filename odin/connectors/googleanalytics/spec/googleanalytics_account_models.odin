package spec

// The historical account catalog supplies these outside the reader model tables.
@(private)
BASE_MODELS := [?]Model{
	{"GAAccount", []Field{
		{"name", "String!"},
		{"displayName", "String"},
		{"createTime", "String"},
		{"updateTime", "String"},
		{"regionCode", "String"},
		{"deleted", "Boolean"},
		{"gmpOrganization", "String"},
	}},
	{"GADataSharingSettings", []Field{
		{"name", "String!"},
		{"sharingWithGoogleSupportEnabled", "Boolean"},
		{"sharingWithGoogleAssignedSalesEnabled", "Boolean"},
		{"sharingWithGoogleAnySalesEnabled", "Boolean"},
		{"sharingWithGoogleProductsEnabled", "Boolean"},
		{"sharingWithOthersEnabled", "Boolean"},
	}},
}
