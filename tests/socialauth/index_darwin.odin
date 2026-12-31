package socialauth_consumer

import "core:fmt"
import "core:testing"
import auth "../../odin/connectors/auth"
import secret "../../odin/connectors/secret"

@(test)
google_role_codes_are_disjoint :: proc(t: ^testing.T) {
	root, ready := private_root(t)
	if !ready {return}
	defer destroy_root(t, root)
	store, opened := auth.open(root, false)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&store)
	access, made := secret.make_secret("synthetic-index-access")
	if !testing.expect(t, made) {return}
	defer secret.destroy(&access)
	// The index sequence is an on-disk compatibility surface. In particular
	// the four Ads subjects share one scope and still require different roles.
	subjects := [14]string{
		"youtube:reader", "youtube:writer",
		"google-marketing:google-ads:reader", "google-marketing:google-ads:writer",
		"google-marketing:google-ads:deleter", "google-marketing:google-ads:admin",
		"google-marketing:adsense:reader", "google-marketing:admob:reader",
		"google-marketing:admob:writer", "google-marketing:analytics-data:reader",
		"google-marketing:search-console:reader", "google-analytics:reader",
		"google-analytics:writer", "google-analytics:admin",
	}
	for subject, i in subjects {
		testing.expect_value(t, auth.social_google_subject(u8(i + 9)), subject)
		alias := fmt.aprintf("role-%d", i)
		defer delete(alias)
		grant := auth.Grant{
			subject = subject,
			access = access,
			policy = "synthetic-index-policy",
			scopes = "https://www.googleapis.com/auth/adwords",
		}
		_, st := auth.put(&store, "google", alias, grant, observed = auth.Observed{})
		if !testing.expect_value(t, st, auth.Status.Ok) {return}
		indexed, checked := auth.inspect_indexed(&store, "google", alias, subject)
		defer auth.summary_destroy(&indexed)
		testing.expect(t, checked == .Ok && indexed.subject == subject && indexed.generation == 1)
		for other_subject in subjects {
			if other_subject == subject {continue}
			wrong, refused := auth.inspect_indexed(&store, "google", alias, other_subject)
			defer auth.summary_destroy(&wrong)
			testing.expect(t, refused == .Conflict && wrong == auth.Summary{})
		}
		legacy := grant
		legacy.policy = ""
		_, downgrade := auth.put(&store, "google", alias, legacy)
		testing.expect_value(t, downgrade, auth.Status.Invalid)
	}
}
