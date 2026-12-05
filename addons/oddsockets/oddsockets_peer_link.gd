class_name OddSocketsPeerLink
extends RefCounted
## A link to one other player in one channel. Get it from
## [method OddSocketsPeers.open_async] or [signal OddSocketsPeers.incoming].
##
## Two lanes, the same on every OddSockets SDK: unreliable (data channel id 0,
## unordered, no retransmits) for positions, reliable (id 1, ordered) for
## events. Data is bytes; text sent by a JS player arrives as its UTF-8 bytes.
##
## Godot's WebRTC has no rollback, ICE restart or stats, so a Godot link starts
## a fresh connection (a "reset" both sides follow) where other SDKs restart,
## and reports no round trip.

## Data on the unreliable lane.
signal unreliable(data: PackedByteArray)
## Data on the reliable lane.
signal reliable(data: PackedByteArray)
## "channel" (no link: data goes through OddSockets to that one player and
## counts as messages), "direct" (player to player) or "closed".
signal path_changed(path: String)
signal closed(reason: String)
signal link_error(message: String)

const LANE_UNRELIABLE := 0
const LANE_RELIABLE := 1
const DISCONNECT_GRACE_MSEC := 3000
const MAX_RESETS := 3

var channel: String
var user_id: String
var path: String = "channel"
## Godot's WebRTC reports no stats: always -1.
var round_trip_ms: int = -1

var _peers: OddSocketsPeers
var _client: OddSocketsClient
var _incoming: bool
var _ice_servers: Array = []
var _ready := false
var _closed := false
var _pc: WebRTCPeerConnection
var _lanes: Array = [null, null]
var _gen := 0
var _remote_conn := ""
# Ids of this link and of the other player's link: messages of a link that has
# since closed must not land in the next one between the same players.
var _sid := "%08x" % (randi() & 0x7fffffff)
var _remote_sid := ""
var _making_offer := false
var _has_remote := false
var _held_candidates: Array = []
var _inbox: Array = []
var _reliable_queue: Array = []
var _reliable_busy := false
var _resets := 0
var _down_since_msec := -1
# This side sent a reset and is offering; cleared once an answer lands.
var _reset_pending := false
# A reset and the offer after it carry one reset id: messages can arrive out of
# order, so whichever arrives first applies the reset and the other is a no-op.
var _offer_reset_id := ""
var _last_reset_id := ""
var _trace := OS.get_environment("ODDSOCKETS_PEER_TRACE") == "1"
var _local_ufrag := ""
var _remote_ufrag := ""


func _init(peers: OddSocketsPeers, channel_name: String, other_user_id: String, incoming: bool) -> void:
	_peers = peers
	_client = peers._client
	channel = channel_name
	user_id = other_user_id
	_incoming = incoming


## Send on the unreliable lane. Returns the path it went on.
func send_unreliable(data: PackedByteArray) -> String:
	return _send(data, LANE_UNRELIABLE)


## Send on the reliable lane. Returns the path it went on.
func send_reliable(data: PackedByteArray) -> String:
	return _send(data, LANE_RELIABLE)


## Close the link. The other player's link closes too.
func close() -> void:
	if _closed:
		return
	_send_signal({"k": "bye"})
	_shutdown("closed")


# ── internal ──

func _start_async(options: Dictionary) -> void:
	if options.get("relay_only", false):
		link_error.emit("relay-only mode is not available on Godot: its WebRTC extension ignores the transport policy")
		_shutdown("relay-only not supported")
		return
	if options.has("ice_servers"):
		_ice_servers = _usable_ice_servers(options["ice_servers"])
	else:
		_ice_servers = _usable_ice_servers(await _peers._resolve_ice_servers_async(channel))
	if _closed:
		return
	if not _make_pc():
		return
	_ready = true
	if not _incoming:
		_offer()


# Godot's WebRTC extension relays over UDP only: TURN over TCP or TLS would only
# log warnings and fail logins, so keep STUN and UDP TURN URLs.
static func _usable_ice_servers(servers: Array) -> Array:
	var usable := []
	for s in servers:
		if typeof(s) != TYPE_DICTIONARY:
			continue
		var urls = s.get("urls", [])
		var kept := []
		for u in (urls if typeof(urls) == TYPE_ARRAY else [urls]):
			var url := str(u)
			if url.begins_with("stun:") or (url.begins_with("turn:") and not url.contains("transport=tcp")):
				kept.append(url)
		if kept.is_empty():
			continue
		var entry: Dictionary = s.duplicate()
		entry["urls"] = kept
		usable.append(entry)
	return usable


# A fresh connection with both lanes. Events from an older one are ignored by
# generation.
func _make_pc() -> bool:
	_drop_pc()
	_gen += 1
	var gen := _gen
	_pc = WebRTCPeerConnection.new()
	var err := _pc.initialize({"iceServers": _ice_servers})
	if err != OK:
		link_error.emit("WebRTC is not available (%s): install the webrtc-native extension" % error_string(err))
		_shutdown("no WebRTC")
		return false
	_lanes[LANE_UNRELIABLE] = _pc.create_data_channel("os-unreliable",
		{"negotiated": true, "id": LANE_UNRELIABLE, "ordered": false, "maxRetransmits": 0})
	_lanes[LANE_RELIABLE] = _pc.create_data_channel("os-reliable",
		{"negotiated": true, "id": LANE_RELIABLE, "ordered": true})
	for dc in _lanes:
		(dc as WebRTCDataChannel).write_mode = WebRTCDataChannel.WRITE_MODE_BINARY
	_pc.session_description_created.connect(_on_local_description.bind(gen))
	_pc.ice_candidate_created.connect(_on_local_candidate.bind(gen))
	_making_offer = false
	_has_remote = false
	_local_ufrag = ""
	_remote_ufrag = ""
	_held_candidates.clear()
	_down_since_msec = -1
	return true


func _drop_pc() -> void:
	if _pc != null:
		_pc.close()
	_pc = null
	_lanes = [null, null]


func _offer() -> void:
	_making_offer = true
	_pc.create_offer()


# Start over on a fresh connection: the other player drops theirs and waits for
# this player's offer. Stands in for the ICE restart Godot doesn't have.
func _reset_and_offer() -> void:
	if _closed or _resets >= MAX_RESETS:
		return
	_resets += 1
	var rid := "%08x" % (randi() & 0x7fffffff)
	_send_signal({"k": "reset", "r": rid})
	if _make_pc():
		_reset_pending = true
		_offer_reset_id = rid
		_offer()


func _on_local_description(type: String, sdp: String, gen: int) -> void:
	if gen != _gen or _closed:
		return
	_pc.set_local_description(type, sdp)
	_local_ufrag = _ufrag_of(sdp)
	var env := {"k": "desc", "d": {"type": type, "sdp": sdp}}
	if type == "offer":
		_making_offer = false
		if not _offer_reset_id.is_empty():
			env["r"] = _offer_reset_id
			_offer_reset_id = ""
	_send_signal(env)


func _on_local_candidate(media: String, index: int, name: String, gen: int) -> void:
	if gen != _gen or _closed:
		return
	# The ICE username ties a candidate to its description, as browsers do, so
	# the other side can drop candidates of a description it never took.
	_send_signal({"k": "cand", "d": {"candidate": name, "sdpMid": media, "sdpMLineIndex": index, "usernameFragment": _local_ufrag}})


func _handle_signal(signal_data: Dictionary) -> void:
	_inbox.append(signal_data)


func _process_signal(signal_data: Dictionary) -> void:
	var msg = signal_data.get("data")
	if typeof(msg) != TYPE_DICTIONARY:
		return
	if _trace:
		print("[peer %s->%s] IN %s%s %s pending=%s" % [_client._config.user_id, user_id, msg.get("k"),
			(":" + str(msg["d"].get("type", ""))) if typeof(msg.get("d")) == TYPE_DICTIONARY and msg["d"].has("type") else "",
			_state_str(), _reset_pending])
	var kind := str(msg.get("k", ""))
	var from_conn := str(signal_data.get("fromConn", ""))
	var d = msg.get("d")

	# Bind to the other player's connection. A fresh offer, a 'conn' notice or
	# a reset rebinds it; anything else from another connection is stale.
	var rebinds := kind == "conn" or kind == "reset" \
		or (kind == "desc" and typeof(d) == TYPE_DICTIONARY and str(d.get("type", "")) == "offer")
	if _remote_conn.is_empty() or rebinds:
		_remote_conn = from_conn
	elif from_conn != _remote_conn:
		return
	var msg_sid := str(msg.get("s", ""))
	if not msg_sid.is_empty():
		if _remote_sid.is_empty() or rebinds:
			_remote_sid = msg_sid
		elif msg_sid != _remote_sid:
			return

	match kind:
		"desc":
			var rid := str(msg.get("r", ""))
			if not rid.is_empty() and rid != _last_reset_id:
				# The offer of a reset that hasn't arrived yet: apply the reset now.
				if not _apply_reset(rid):
					return
			_on_description(d)
		"cand":
			if typeof(d) != TYPE_DICTIONARY or str(d.get("candidate", "")).is_empty():
				return
			# A candidate can overtake the description it belongs to; hold it.
			if not _has_remote:
				_held_candidates.append(d)
			else:
				_add_candidate(d)
		"msg":
			var lane := LANE_RELIABLE if int(msg.get("l", 0)) == LANE_RELIABLE else LANE_UNRELIABLE
			var bytes: PackedByteArray
			if msg.has("b"):
				bytes = Marshalls.base64_to_raw(str(msg["b"]))
			else:
				bytes = JSON.stringify(msg.get("d")).to_utf8_buffer()
			_deliver(lane, bytes)
		"reset":
			var rid := str(msg.get("r", ""))
			if not rid.is_empty() and rid == _last_reset_id:
				return  # already applied by its offer
			_apply_reset(rid)
		"conn":
			if not _is_linked() and _polite():
				_reset_and_offer()
		"bye":
			_shutdown("closed by the other player")


# The other player started over and will offer: drop this connection and wait.
# When both reset at once the polite side yields and the other keeps its own
# offer (the same rule as for crossing offers). Returns false when ignored.
func _apply_reset(rid: String) -> bool:
	if _reset_pending and not _polite():
		return false
	_last_reset_id = rid
	_make_pc()
	_reset_pending = false
	return true


func _on_description(d) -> void:
	if typeof(d) != TYPE_DICTIONARY:
		return
	var type := str(d.get("type", ""))
	var sdp := str(d.get("sdp", ""))
	if type == "offer":
		# This side reset and is offering on a fresh connection; the other side
		# follows the reset, so an offer it sent before seeing it is stale.
		if _reset_pending:
			return
		var stable := _pc.get_signaling_state() == WebRTCPeerConnection.SIGNALING_STATE_STABLE
		var collision := _making_offer or not stable
		if collision and not _polite():
			return  # the other side yields
		if _has_remote:
			# An offer on a link that was already set up: the other side is
			# restarting it. Godot can't restart ICE, and answering on a fresh
			# connection would change the security fingerprint under the other
			# side's existing one, so both start over: reset, then offer.
			_reset_and_offer()
			return
		if collision:
			# Yielding on a collision: Godot can't roll back, so take the offer on
			# a fresh connection.
			if not _make_pc():
				return
		_pc.set_remote_description("offer", sdp)  # the answer arrives as session_description_created
		_remote_ufrag = _ufrag_of(sdp)
		_has_remote = true
		_flush_candidates()
	elif type == "answer":
		if _pc.get_signaling_state() != WebRTCPeerConnection.SIGNALING_STATE_HAVE_LOCAL_OFFER:
			return
		_pc.set_remote_description("answer", sdp)
		_reset_pending = false
		_remote_ufrag = _ufrag_of(sdp)
		_has_remote = true
		_flush_candidates()


func _flush_candidates() -> void:
	# Held candidates may belong to a connection since replaced; those are
	# expected to be refused.
	for c in _held_candidates:
		_add_candidate(c)
	_held_candidates.clear()


func _add_candidate(d: Dictionary) -> void:
	# A candidate of another description (one rolled back or replaced) can't apply.
	var ufrag := str(d.get("usernameFragment", ""))
	if not ufrag.is_empty() and not _remote_ufrag.is_empty() and ufrag != _remote_ufrag:
		return
	# Godot's ICE has no TCP; a TCP candidate would only log a warning. And a
	# connection that has closed takes none.
	var fields := str(d["candidate"]).split(" ")
	if fields.size() > 2 and fields[2].to_lower() == "tcp":
		return
	if _pc.get_connection_state() == WebRTCPeerConnection.STATE_CLOSED:
		return
	_pc.add_ice_candidate(str(d.get("sdpMid", "0")), int(d.get("sdpMLineIndex", 0)), str(d["candidate"]))


# Polite side yields on a collision; every SDK compares the same two ids.
func _polite() -> bool:
	return _client.connection_id < _remote_conn


func _is_linked() -> bool:
	return _pc != null \
		and _pc.get_connection_state() == WebRTCPeerConnection.STATE_CONNECTED \
		and _lanes[0] != null and (_lanes[0] as WebRTCDataChannel).get_ready_state() == WebRTCDataChannel.STATE_OPEN \
		and _lanes[1] != null and (_lanes[1] as WebRTCDataChannel).get_ready_state() == WebRTCDataChannel.STATE_OPEN


static func _ufrag_of(sdp: String) -> String:
	var at := sdp.find("a=ice-ufrag:")
	if at < 0:
		return ""
	var start := at + "a=ice-ufrag:".length()
	var end := sdp.find("\n", start)
	return sdp.substr(start, (end if end >= 0 else sdp.length()) - start).strip_edges()


func _poll() -> void:
	if _closed:
		return
	if _ready:
		while not _inbox.is_empty() and not _closed:
			_process_signal(_inbox.pop_front())
	if _pc == null or _closed:
		return
	_pc.poll()
	for lane in [LANE_UNRELIABLE, LANE_RELIABLE]:
		var dc: WebRTCDataChannel = _lanes[lane]
		if dc == null:
			continue
		dc.poll()
		while dc.get_available_packet_count() > 0:
			_deliver(lane, dc.get_packet())

	var state := _pc.get_connection_state()
	if state == WebRTCPeerConnection.STATE_CONNECTED:
		_down_since_msec = -1
		_resets = 0
	elif _has_remote and (state == WebRTCPeerConnection.STATE_DISCONNECTED or state == WebRTCPeerConnection.STATE_FAILED
			or state == WebRTCPeerConnection.STATE_CLOSED):
		# Give a dropped link a moment to recover by itself; then the polite
		# side starts over (the other side follows its reset).
		if _down_since_msec < 0:
			_down_since_msec = Time.get_ticks_msec()
		elif Time.get_ticks_msec() - _down_since_msec > DISCONNECT_GRACE_MSEC \
				and (_polite() or state == WebRTCPeerConnection.STATE_CLOSED):
			# A connection closed under this link is known only here, so this side
			# starts over whichever side is polite; the other may take much longer
			# to notice the link is dead.
			_reset_and_offer()
	_set_path("direct" if _is_linked() else "channel")


func _set_path(new_path: String) -> void:
	if new_path == path:
		return
	path = new_path
	path_changed.emit(new_path)


func _deliver(lane: int, data: PackedByteArray) -> void:
	if lane == LANE_RELIABLE:
		reliable.emit(data)
	else:
		unreliable.emit(data)


func _send(data: PackedByteArray, lane: int) -> String:
	if _closed:
		link_error.emit("link is closed")
		return "closed"
	# Reliable data still queued on the channel goes first, so the lane stays in order.
	var queued := lane == LANE_RELIABLE and (_reliable_busy or not _reliable_queue.is_empty())
	if not queued and path == "direct" and _is_linked():
		(_lanes[lane] as WebRTCDataChannel).put_packet(data)
		return path
	var env := {"k": "msg", "l": lane, "b": Marshalls.raw_to_base64(data)}
	if lane == LANE_RELIABLE:
		# The worker handles each message on its own, so two in flight can
		# overtake each other: reliable ones go one at a time.
		_reliable_queue.append(env)
		if not _reliable_busy:
			_pump_reliable()
	else:
		_send_signal(env)
	return "channel"


func _pump_reliable() -> void:
	_reliable_busy = true
	while not _reliable_queue.is_empty() and not _closed:
		await _send_signal(_reliable_queue.pop_front())
	_reliable_busy = false


func _state_str() -> String:
	if _pc == null:
		return "nopc"
	return "sig%d/conn%d/polite=%s" % [_pc.get_signaling_state(), _pc.get_connection_state(), _polite()]


func _send_signal(env: Dictionary) -> void:
	if _trace and env["k"] != "cand":
		print("[peer %s->%s] OUT %s%s %s" % [_client._config.user_id, user_id, env["k"],
			(":" + str(env["d"].get("type", ""))) if env.has("d") and typeof(env["d"]) == TYPE_DICTIONARY and env["d"].has("type") else "", _state_str()])
	if not _client.is_client_connected():
		if env["k"] == "msg":
			link_error.emit("peer_signal (msg): not connected")
		return
	env = env.duplicate()
	env["s"] = _sid
	var body := {"channel": channel, "to": user_id, "data": env}
	if not _remote_conn.is_empty():
		body["toConn"] = _remote_conn
	var sent_on := _client.connection_id
	var res := await _client.emit_with_ack_async("peer_signal", body, 5.0)
	if res.get("ok", false) == true:
		return
	# A candidate refused because the other player is briefly out of the
	# channel (their reconnect) is recovered by that reconnect.
	if env["k"] == "cand" and str(res.get("error", "")) == "PEER_NOT_FOUND":
		return
	# A setup message lost with a dropped connection is recovered by the
	# reconnect ('conn' notice, a reset if the link is down); lost channel-lane
	# data is reported.
	if env["k"] != "msg" and (res.get("lost", false) or (res.get("timeout", false) and _client.connection_id != sent_on)):
		return
	link_error.emit("peer_signal (%s): %s" % [env["k"], str(res.get("message", res.get("error", "failed")))])


func _on_reconnected() -> void:
	if _closed:
		return
	_send_signal({"k": "conn"})
	if not _is_linked() and _has_remote and _polite():
		_reset_and_offer()


func _shutdown(reason: String) -> void:
	if _closed:
		return
	_closed = true
	_drop_pc()
	_peers._remove(self)
	_peers._retire(_remote_sid)
	path = "closed"
	path_changed.emit("closed")
	closed.emit(reason)
