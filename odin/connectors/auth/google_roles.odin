package connector_auth

// Index bytes are permanent. The social roles are bound profiles.
@(private)
FIRST_BOUND_GOOGLE_ROLE :: 5
@(private)
FIRST_SOCIAL_GOOGLE_ROLE :: 9

@(private)
GOOGLE_ROLE_SUBJECTS :: [?]string {
	"",
	"google-service:reader",
	"google-service:writer",
	"google-service:deleter",
	"google-service:admin",
	"google-document-ocr:reader",
	"google-document-ocr:writer",
	"google-document-ocr:deleter",
	"google-storage:reader",
	"youtube:reader",
	"youtube:writer",
	"google-marketing:google-ads:reader",
	"google-marketing:google-ads:writer",
	"google-marketing:google-ads:deleter",
	"google-marketing:google-ads:admin",
	"google-marketing:adsense:reader",
	"google-marketing:admob:reader",
	"google-marketing:admob:writer",
	"google-marketing:analytics-data:reader",
	"google-marketing:search-console:reader",
	"google-analytics:reader",
	"google-analytics:writer",
	"google-analytics:admin",
}

social_google_subject :: proc "contextless" (role: u8) -> string {
	if role < FIRST_SOCIAL_GOOGLE_ROLE || int(role) >= len(GOOGLE_ROLE_SUBJECTS) {return ""}
	subjects := GOOGLE_ROLE_SUBJECTS
	return subjects[role]
}
