package dedicated_cases

import tr "../../../odin/connectors/transport"

exercise :: proc() -> bool {
	hosts := [1]string{"docs.googleapis.com"}
	client: tr.Client
	if tr.client_open(&client, {hosts = hosts[:]}, context.allocator) != .None {
		return false
	}
	defer tr.client_close(&client)
	return client.ready && client.options.test == nil && client.options.endpoint == nil &&
	       !client.options.any_host && len(client.options.hosts) == 1 &&
	       raw_data(client.options.hosts) == &hosts[0]
}
