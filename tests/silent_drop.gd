extends SceneTree
## Silent drop: the network path dies with no close frame (a phone changing
## networks, a NAT timeout). The client must notice from the missing server
## pings, reconnect, resubscribe and receive again (BUG-2026-1203-0022).
## Run against QA:
##   PROBE_KEY=<key> ODDSOCKETS_MANAGER_URL=https://<qa manager> \
##     godot --headless --path . --script res://tests/silent_drop.gd

## Recovery is bounded by the ping window the server announces (interval +
## timeout), plus time to reconnect and resubscribe.
const RECONNECT_MARGIN_S := 30.0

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
	var suffix := str(Time.get_ticks_msec() % 100000)
	var channel_name := "godot-silent-%s" % suffix

	var listener := _make_client(api_key, "silent-%s-listener" % suffix)
	var speaker := _make_client(api_key, "silent-%s-speaker" % suffix)
	_check(not (await listener.connect_async()).has("error"), "listener connects")
	_check(not (await speaker.connect_async()).has("error"), "speaker connects")
	var lch: OddSocketsChannel = listener.get_channel(channel_name)
	await lch.subscribe_async({})
	var sch: OddSocketsChannel = speaker.get_channel(channel_name)
	await sch.subscribe_async({})

	var got: Array = []
	lch.message_received.connect(func(d): got.append(str(d.get("message", ""))))
	var reconnects: Array = []
	listener.reconnected.connect(func(): reconnects.append(Time.get_ticks_msec()))

	# The path dies: from now on the listener's socket delivers nothing and
	# sends nothing, and no close ever arrives.
	var t0 := Time.get_ticks_msec()
	print("  ping window read from the server: %d ms" % listener._ping_window_msec)
	listener._test_stalled_ws = listener._ws
	print("  stalled the listener's socket on worker ", listener.worker_info.get("workerId", "?"))

	var window_s: float = listener._ping_window_msec / 1000.0
	var recover_within_s: float = window_s + RECONNECT_MARGIN_S
	var deadline := t0 + int(recover_within_s * 1000.0)
	while reconnects.is_empty() and Time.get_ticks_msec() < deadline:
		await process_frame
	var took: float = (reconnects[0] - t0) / 1000.0 if not reconnects.is_empty() else -1.0
	_check(not reconnects.is_empty(), "listener notices the silent drop and reconnects within the ping window + %d s (%d s)" % [int(RECONNECT_MARGIN_S), int(recover_within_s)],
		"still connected=%s after %d s" % [listener.is_client_connected(), int(recover_within_s)])
	if took >= 0.0:
		print("  reconnected %.1f s after the drop, on worker %s" % [took, listener.worker_info.get("workerId", "?")])

	var nonce := "after-silent-drop-%s" % suffix
	await sch.publish_async({"text": nonce})
	var until := Time.get_ticks_msec() + 10000
	var delivered := false
	while not delivered and Time.get_ticks_msec() < until:
		for m in got:
			if m.contains(nonce):
				delivered = true
		await process_frame
	_check(delivered, "message delivered to the listener after the silent drop")

	listener.disconnect_client()
	speaker.disconnect_client()
	_finish()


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


func _finish() -> void:
	if failures.is_empty():
		print("\n=== ALL PASS ===")
	else:
		print("\n=== %d FAILURES: %s ===" % [failures.size(), ", ".join(failures)])
	quit(0 if failures.is_empty() else 1)
