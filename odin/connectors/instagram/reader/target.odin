package instagram_reader

import "core:strings"
import ig ".."
import spec "../spec"

MESSAGE_FIELDS :: "id,created_time,is_unsupported,from{id,username},to{id,username},message,attachments{type,url}"

// Target borrows the caller's buffer until it is next written.
target :: proc(view: spec.Read, buffer: []u8) -> (string, bool) {
 if spec.validate(view.id, view) != .Ok {return "", false}
 row := spec.get(view.id)
 s := view.selection.values
 out := ig.Buffer{bytes = buffer}
 ig.graph_path(&out, row, view.selection)
 started := false
 projection := row.projection
 field_storage: [4608]u8
 fields := ig.Buffer{bytes = field_storage[:]}
 #partial switch view.id {
 case .Business_Discovery:
  ig.put(&fields, "business_discovery.username(")
  ig.put(&fields, s[.Username])
  ig.put(&fields, "){id,username,name,biography,website,followers_count,media_count}")
 case .Insights_Account, .Insights_Media:
  ig.param(&out, &started, "metric", s[.Metric])
  if s[.Period] != "" {ig.param(&out, &started, "period", s[.Period])}
 case .OEmbed:
  ig.param(&out, &started, "url", s[.Url])
  if s[.Max_Width] != "" {ig.param(&out, &started, "maxwidth", s[.Max_Width])}
  if s[.Hide_Caption] != "" {ig.param(&out, &started, "hidecaption", s[.Hide_Caption])}
  if s[.Omit_Script] != "" {ig.param(&out, &started, "omitscript", s[.Omit_Script])}
 case .Hashtag_Search, .Hashtag_Top, .Hashtag_Recent, .Shopping_Products:
  ig.param(&out, &started, "user_id", s[.Target_Account])
  if s[.Query] != "" {ig.param(&out, &started, "q", strings.trim_space(s[.Query]))}
 case .Shopping_Appeal_Status:
  ig.param(&out, &started, "product_id", s[.Product_Id])
 case .Mention_Media:
  ig.put(&fields, "mentioned_media.media_id(")
  ig.put(&fields, s[.Media_Id])
  ig.put(&fields, "){id,caption,media_type,media_url,permalink")
  if s[.Comments_Limit] != "" || s[.Comments_After] != "" {
   nested(&fields, ",comments", s[.Comments_Limit] if s[.Comments_Limit] != "" else "25", s[.Comments_After])
   ig.put(&fields, "{id,text,username,timestamp}")
  }
  ig.byte(&fields, '}')
 case .Mention_Comment:
  ig.put(&fields, "mentioned_comment.comment_id(")
  ig.put(&fields, s[.Comment_Id])
  ig.put(&fields, "){id,text,username}")
 case .Conversations_List, .Conversations_Find, .Conversation_Find:
  if view.id != .Conversations_List {
   id := s[.Recipient_Igsid] if view.id == .Conversations_Find else s[.Instagram_Scoped_User_Id]
   ig.param(&out, &started, "user_id", id)
  }
  if view.login == .Facebook {ig.param(&out, &started, "platform", "instagram")}
 case .Messages_List:
  nested(&fields, "messages", s[.Limit], s[.After])
  ig.byte(&fields, '{')
  ig.put(&fields, MESSAGE_FIELDS)
  ig.byte(&fields, '}')
 }
 if fields.failed {return "", false}
 if fields.used > 0 {projection = ig.text(&fields)}
 if projection != "" {ig.param(&out, &started, "fields", projection)}
 if view.id != .Messages_List {
  if s[.Limit] != "" {ig.param(&out, &started, "limit", s[.Limit])}
  if s[.After] != "" {ig.param(&out, &started, "after", s[.After])}
 }
 if out.failed {return "", false}
 return ig.text(&out), true
}

@(private)
nested :: proc(b: ^ig.Buffer, name, limit, after: string) {
 ig.put(b, name)
 if limit != "" {ig.put(b, ".limit("); ig.put(b, limit); ig.byte(b, ')')}
 if after != "" {ig.put(b, ".after("); ig.put(b, after); ig.byte(b, ')')}
}
