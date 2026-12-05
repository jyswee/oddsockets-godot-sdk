class_name OddSocketsPeers
extends RefCounted
## Direct links between players in OddSockets channels, for one client. Get it
## with [code]client.peers()[/code].
##
## Setup messages travel over the existing OddSockets connection (targeted at
## one player, never stored); game data then flows player to player. Until a
## link is up, and whenever it drops, data still reaches that one player
## through OddSockets. Same wire format as the JS and Unity SDKs.

## The other player opened a link to this one. Connect your handlers here.
signal incoming(link: OddSocketsPeerLink)

## Options for links the other player opens: `{ "ice_servers": Array }`.
var default_options: Dictionary = {}

var _client: OddSocketsClient
var _links: Dictionary = {}
var _ice_unsupported := false
# Ids of links that have closed: their late messages are dropped so they can't
# land in a newer link between the same two players.
var _dead_sids: Array[String] = []


func _init(client: OddSocketsClient) -> void:
	_client = client
	client.reconnected.connect(_on_reconnected)


## Open a link to another player. Both players must be subscribed to the
## channel. Both may call this at the same moment; the SDK settles who leads.
## Options: `ice_servers` (Array of `{ "urls": [...], "username", "credential" }`;
## when omitted the worker is asked). Relay-only mode is not available on
## Godot: its WebRTC extension ignores the transport policy.
func open_async(channel: String, user_id: String, options: Dictionary = {}) -> OddSocketsPeerLink:
	var key := _key(channel, user_id)
	if _links.has(key):
		return _links[key]
	var link := OddSocketsPeerLink.new(self, channel, user_id, false)
	_links[key] = link
	await link._start_async(options if not options.is_empty() else default_options)
	return link


## The open link to a player in a channel, or null.
func get_link(channel: String, user_id: String) -> OddSocketsPeerLink:
	return _links.get(_key(channel, user_id))


func _retire(sid: String) -> void:
	if sid.is_empty() or _dead_sids.has(sid):
		return
	_dead_sids.append(sid)
	if _dead_sids.size() > 256:
		_dead_sids.pop_front()


func _remove(link: OddSocketsPeerLink) -> void:
	var key := _key(link.channel, link.user_id)
	if _links.get(key) == link:
		_links.erase(key)


func _resolve_ice_servers_async(channel: String) -> Array:
	if _ice_unsupported:
		return []
	var res := await _client.emit_with_ack_async("peer_ice", {"channel": channel}, 3.0)
	if res.get("ok", false) == true and typeof(res.get("iceServers")) == TYPE_ARRAY:
		return res["iceServers"]
	if res.get("timeout", false):
		# This worker does not hand out ICE servers; don't wait again.
		_ice_unsupported = true
	return []


func _on_signal(signal_data: Dictionary) -> void:
	# Addressed to another of this player's connections.
	var to_conn = signal_data.get("toConn")
	if to_conn != null and str(to_conn) != "" and str(to_conn) != _client.connection_id:
		return
	var sid := str(signal_data.get("data", {}).get("s", ""))
	if not sid.is_empty() and _dead_sids.has(sid):
		return
	var channel := str(signal_data.get("channel", ""))
	var from := str(signal_data.get("from", ""))
	if channel.is_empty() or from.is_empty():
		return
	var key := _key(channel, from)
	var link: OddSocketsPeerLink = _links.get(key)
	if link == null:
		if str(signal_data.get("data", {}).get("k", "")) == "bye":
			return
		link = OddSocketsPeerLink.new(self, channel, from, true)
		_links[key] = link
		incoming.emit(link)
		link._start_async(default_options)
	link._handle_signal(signal_data)


func _on_reconnected() -> void:
	for link in _links.values():
		(link as OddSocketsPeerLink)._on_reconnected()


func _poll() -> void:
	for link in _links.values():
		(link as OddSocketsPeerLink)._poll()


static func _key(channel: String, user_id: String) -> String:
	return channel + "\n" + user_id
