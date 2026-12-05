extends SceneTree
## Peer links (FEAT-2026-1204-0044) against a live service with real clients.
## Needs the webrtc-native extension in addons/webrtc_native (Godot's WebRTC
## does nothing on desktop without it). Run against QA:
##   PROBE_KEY=<key> ODDSOCKETS_MANAGER_URL=https://<qa manager> \
##     godot --headless --path . --script res://tests/peer_link_regression.gd
## With XSDK_CHANNEL + XSDK_PARTNER set it also links with a JS-SDK player
## (tests/js_peer_link.js) waiting in that channel.

var failures: Array[String] = []


func _initialize() -> void:
	_run()


func _run() -> void:
	await process_frame
	var api_key := OS.get_environment("PROBE_KEY")
	if api_key.is_empty():
		push_error("PROBE_KEY env required")
		quit(2)
		return
	var run := str(Time.get_ticks_msec() % 1000000)
	var ch_name := "os-qa-regression-godot-%s-peer" % run
	var A := "ga" + run
	var B := "gb" + run
	var C := "gc" + run

	var a := _make_client(api_key, A)
	var b := _make_client(api_key, B)
	var c := _make_client(api_key, C)
	for cl in [a, b, c]:
		var r: Dictionary = await cl.connect_async()
		_check(not r.has("error"), "connect %s (%s)" % [cl._config.user_id, cl.worker_info.get("workerId", "?")], str(r))
		var s: Dictionary = await cl.get_channel(ch_name).subscribe_async()
		_check(not s.has("error"), "subscribe %s" % cl._config.user_id, str(s))

	# ── both open at the same moment ──
	var t0 := Time.get_ticks_msec()
	var la_box := []
	var lb_box := []
	_open_into(a, ch_name, B, la_box)
	_open_into(b, ch_name, A, lb_box)
	await _until(func(): return la_box.size() == 1 and lb_box.size() == 1, 10.0)
	var la: OddSocketsPeerLink = la_box[0]
	var lb: OddSocketsPeerLink = lb_box[0]
	var errors: Array[String] = []
	la.link_error.connect(func(m): errors.append("a: " + m))
	lb.link_error.connect(func(m): errors.append("b: " + m))
	var at_b_rel: Array[String] = []
	var at_b_unrel: Array[String] = []
	var at_a_rel: Array[String] = []
	lb.reliable.connect(func(d): at_b_rel.append(d.get_string_from_utf8()))
	lb.unreliable.connect(func(d): at_b_unrel.append(d.get_string_from_utf8()))
	la.reliable.connect(func(d): at_a_rel.append(d.get_string_from_utf8()))

	var early := la.send_reliable(("early-" + run).to_utf8_buffer())
	_check(early == "channel", "before the link, data goes through the channel", early)
	await _until(func(): return at_b_rel.has("early-" + run), 5.0)
	_check(at_b_rel.has("early-" + run), "early message arrives")
	await _until(func(): return la.path == "direct" and lb.path == "direct", 20.0)
	_check(la.path == "direct" and lb.path == "direct", "both sides direct (both opened at once)",
		"%s/%s after %d ms" % [la.path, lb.path, Time.get_ticks_msec() - t0])
	print("  link up after %d ms" % (Time.get_ticks_msec() - t0))

	# ── both lanes ──
	at_b_rel.clear()
	at_b_unrel.clear()
	var sent_on := {}
	for i in 50:
		sent_on[la.send_reliable(("r%d" % i).to_utf8_buffer())] = true
		sent_on[la.send_unreliable(("u%d" % i).to_utf8_buffer())] = true
	await _until(func(): return at_b_rel.size() >= 50, 5.0)
	await _wait(0.3)
	var in_order := at_b_rel.size() == 50
	for i in at_b_rel.size():
		in_order = in_order and at_b_rel[i] == "r%d" % i
	_check(sent_on.keys() == ["direct"], "all sends went direct", str(sent_on.keys()))
	_check(in_order, "50 reliable, in order", str(at_b_rel.size()))
	_check(at_b_unrel.size() >= 45, "unreliable delivered", "%d/50" % at_b_unrel.size())

	# ── a player b never opened: incoming ──
	var incoming_box := []
	b.peers().incoming.connect(func(l): if l.user_id == C: incoming_box.append(l))
	var lc: OddSocketsPeerLink = await c.peers().open_async(ch_name, B)
	await _until(func(): return incoming_box.size() == 1, 8.0)
	_check(incoming_box.size() == 1, "b sees the incoming link")
	var from_c: Array[String] = []
	if incoming_box.size() == 1:
		(incoming_box[0] as OddSocketsPeerLink).reliable.connect(func(d): from_c.append(d.get_string_from_utf8()))
	await _until(func(): return lc.path == "direct", 15.0)
	_check(lc.path == "direct", "incoming link goes direct", lc.path)
	lc.send_reliable("hi-from-c".to_utf8_buffer())
	await _until(func(): return from_c.has("hi-from-c"), 5.0)
	_check(from_c.has("hi-from-c"), "incoming link carries data")
	var c_closed := []
	if incoming_box.size() == 1:
		(incoming_box[0] as OddSocketsPeerLink).closed.connect(func(r): c_closed.append(r))
	var old_sid := lc._sid
	lc.close()
	await _until(func(): return c_closed.size() == 1, 5.0)
	_check(c_closed == ["closed by the other player"], "b sees c close", str(c_closed))

	# ── a late message from c's CLOSED link must not land in c's next link ──
	var lc2: OddSocketsPeerLink = await c.peers().open_async(ch_name, B)
	await _until(func(): return lc2.path == "direct" and b.peers().get_link(ch_name, C) != null and b.peers().get_link(ch_name, C).path == "direct", 15.0)
	var inc2: OddSocketsPeerLink = b.peers().get_link(ch_name, C)
	var stale_errors: Array[String] = []
	lc2.link_error.connect(func(m): stale_errors.append("c: " + m))
	if inc2 != null:
		inc2.link_error.connect(func(m): stale_errors.append("b: " + m))
	await c.emit_with_ack_async("peer_signal", {"channel": ch_name, "to": B,
		"data": {"k": "reset", "s": old_sid}})
	await _wait(3.0)
	var still: Array[String] = []
	lc2.reliable.connect(func(d): still.append(d.get_string_from_utf8()))
	if inc2 != null:
		inc2.send_reliable("still-here".to_utf8_buffer())
	await _until(func(): return still.has("still-here"), 5.0)
	_check(lc2.path == "direct" and inc2 != null and inc2.path == "direct" and stale_errors.is_empty() and still.has("still-here"),
		"a stale reset from a closed link leaves the new link alone", "%s/%s %s %s" % [lc2.path, inc2.path if inc2 else "none", str(stale_errors), str(still)])
	lc2.close()
	await _wait(0.5)

	# ── a's server connection drops; the link is player to player ──
	var old_conn := a.connection_id
	var reconnected := []
	a.reconnected.connect(func(): reconnected.append(true))
	a._on_socket_lost(-1, "test drop")
	await _until(func(): return reconnected.size() > 0, 30.0)
	_check(reconnected.size() > 0 and a.connection_id != old_conn, "a reconnected on a new connection")
	_check(la.path == "direct" and lb.path == "direct", "link stayed direct through it", "%s/%s" % [la.path, lb.path])
	at_a_rel.clear()
	lb.send_reliable("after-reconnect".to_utf8_buffer())
	await _until(func(): return at_a_rel.has("after-reconnect"), 5.0)
	_check(at_a_rel.has("after-reconnect"), "b -> a over the link after the reconnect")
	await _wait(1.5)

	# ── a's side of the link dies with no goodbye: fall back, then start over ──
	var t1 := Time.get_ticks_msec()
	la._pc.close()
	await _until(func(): return lb.path == "channel", 40.0)
	_check(lb.path == "channel", "b falls back to the channel", "%d ms" % (Time.get_ticks_msec() - t1))
	var fb := lb.send_reliable("via-channel".to_utf8_buffer())
	await _until(func(): return at_a_rel.has("via-channel"), 8.0)
	_check(fb == "channel" and at_a_rel.has("via-channel"), "b -> a after the drop reaches a's NEW connection", fb)
	await _until(func(): return la.path == "direct" and lb.path == "direct", 30.0)
	_check(la.path == "direct" and lb.path == "direct", "link comes back direct (reset)",
		"%s/%s after %d ms" % [la.path, lb.path, Time.get_ticks_msec() - t1])
	la.close()

	# ── relay-only is refused, not faked ──
	var ro_errors: Array[String] = []
	var ro: OddSocketsPeerLink = OddSocketsPeerLink.new(c.peers(), ch_name, B, false)
	ro.link_error.connect(func(m): ro_errors.append(m))
	await ro._start_async({"relay_only": true})
	_check(ro.path == "closed" and ro_errors.size() == 1 and ro_errors[0].contains("relay-only"),
		"relay_only is refused with a clear error", str(ro_errors))

	# ── cross-SDK: a JS-SDK player waiting in XSDK_CHANNEL ──
	var x_ch := OS.get_environment("XSDK_CHANNEL")
	var x_partner := OS.get_environment("XSDK_PARTNER")
	if not x_ch.is_empty() and not x_partner.is_empty():
		var g := _make_client(api_key, "godot-" + x_partner)
		await g.connect_async()
		await g.get_channel(x_ch).subscribe_async()
		await _wait(2.0)
		var lx: OddSocketsPeerLink = await g.peers().open_async(x_ch, x_partner)
		var x_rel: Array[String] = []
		var x_unrel: Array[String] = []
		lx.reliable.connect(func(d): x_rel.append(d.get_string_from_utf8()))
		lx.unreliable.connect(func(d): x_unrel.append(d.get_string_from_utf8()))
		lx.link_error.connect(func(m): errors.append("x: " + m))
		await _until(func(): return lx.path == "direct", 20.0)
		_check(lx.path == "direct", "cross-SDK: Godot <-> JS direct", lx.path)
		var xs := {}
		for i in 20:
			xs[lx.send_reliable(("g-r%d" % i).to_utf8_buffer())] = true
			xs[lx.send_unreliable(("g-u%d" % i).to_utf8_buffer())] = true
		await _until(func(): return x_rel.filter(func(x): return x.begins_with("echo:g-r")).size() >= 20 and x_rel.any(func(x): return x.contains("from-js")), 8.0)
		var echoes := x_rel.filter(func(x): return x.begins_with("echo:g-r"))
		var x_order := echoes.size() == 20
		for i in echoes.size():
			x_order = x_order and echoes[i] == "echo:g-r%d" % i
		_check(xs.keys() == ["direct"] and x_order, "cross-SDK: 20 reliable echoes in order", "%d %s" % [echoes.size(), str(xs.keys())])
		_check(x_rel.has("{\"hello\":\"from-js\"}"), "cross-SDK: JSON from JS arrives as its UTF-8 text", str(x_rel.filter(func(x): return not x.begins_with("echo"))))
		await _wait(1.0)
		print("  cross-SDK unreliable echoes: %d/20" % x_unrel.filter(func(x): return x.begins_with("echo:g-u")).size())
		# The Godot side's connection dies with no goodbye: whichever side leads,
		# both start over (reset) and the link comes back direct.
		var tx := Time.get_ticks_msec()
		lx._pc.close()
		await _until(func(): return lx.path == "channel", 30.0)
		await _until(func(): return lx.path == "direct", 40.0)
		_check(lx.path == "direct", "cross-SDK: link comes back direct after the Godot side drops",
			"%s after %d ms" % [lx.path, Time.get_ticks_msec() - tx])
		print("  cross-SDK recovery after %d ms" % (Time.get_ticks_msec() - tx))
		x_rel.clear()
		lx.send_reliable("after-reset".to_utf8_buffer())
		await _until(func(): return x_rel.has("echo:after-reset"), 5.0)
		_check(x_rel.has("echo:after-reset"), "cross-SDK: data flows after the reset", str(x_rel))
		lx.send_reliable("bye-now".to_utf8_buffer())
		await _wait(1.0)
		lx.close()
		g.disconnect_client()

	_check(errors.is_empty(), "no link errors", " | ".join(errors))
	for cl in [a, b, c]:
		cl.disconnect_client()
	await _wait(0.5)
	if failures.is_empty():
		print("ALL PASS")
		quit(0)
	else:
		print("FAIL (%d): %s" % [failures.size(), ", ".join(failures)])
		quit(1)


func _open_into(cl: OddSocketsClient, ch: String, other: String, box: Array) -> void:
	box.append(await cl.peers().open_async(ch, other))


func _until(cond: Callable, seconds: float) -> void:
	var end := Time.get_ticks_msec() + int(seconds * 1000.0)
	while not cond.call() and Time.get_ticks_msec() < end:
		await process_frame


func _wait(seconds: float) -> void:
	await create_timer(seconds).timeout


func _make_client(api_key: String, user_id: String) -> OddSocketsClient:
	var config := OddSocketsConfig.new()
	config.api_key = api_key
	config.user_id = user_id
	config.reconnect_delay_seconds = 0.5
	config.manager_url = OS.get_environment("ODDSOCKETS_MANAGER_URL")
	var client := OddSocketsClient.new()
	client.initialize(config)
	root.add_child(client)
	return client


func _check(cond: bool, name: String, detail: String = "") -> void:
	if cond:
		print("[PASS] ", name)
	else:
		print("[FAIL] ", name, " — ", detail.left(220))
		failures.append(name)
