@tool
extends RefCounted
## The transport of live edit: one JSON line in, one JSON line out, then the connection closes. 127.0.0.1 only.
##
## Request: {"id": 1, "token": "...", "op": "state", ...}. Reply: {"id": 1, "ok": true, "result": {...}} or
## {"id": 1, "ok": false, "error": {"code", "message"}}. Nothing is dispatched before the token matched, and what is
## refused is answered without repeating what was sent, so a secret in a bad request does not reach a log or a receipt.

const MAX_LINE := 65536
const MAX_PEERS := 8
const PEER_TIMEOUT_MSEC := 5000


class Peer:
	var stream: StreamPeerTCP
	var received := PackedByteArray()
	var since := Time.get_ticks_msec()


var _server := TCPServer.new()
var _peers: Array[Peer] = []
var _token: PackedByteArray
var _session: RefCounted
var _busy := false  # an edit takes some frames; the next request waits for it


func _init(token: String, session: RefCounted) -> void:
	_token = token.sha256_buffer()
	_session = session


func listen() -> Error:
	return _server.listen(0, "127.0.0.1")


func port() -> int:
	return _server.get_local_port()


func stop() -> void:
	for peer in _peers:
		peer.stream.disconnect_from_host()
	_peers.clear()
	_server.stop()


func poll() -> void:
	while _peers.size() < MAX_PEERS and _server.is_connection_available():
		var peer := Peer.new()
		peer.stream = _server.take_connection()
		_peers.append(peer)
	for peer: Peer in _peers.duplicate():
		if _busy:
			return
		if _serve(peer):
			_close(peer)


func _close(peer: Peer) -> void:
	peer.stream.disconnect_from_host()
	_peers.erase(peer)


## True when this connection is finished with; one with a request closes when that is answered.
func _serve(peer: Peer) -> bool:
	peer.stream.poll()
	if peer.stream.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return true
	var available := peer.stream.get_available_bytes()
	if available > 0:
		peer.received.append_array(peer.stream.get_data(mini(available, MAX_LINE + 1))[1])
	var end := peer.received.find(10)
	if end < 0 and peer.received.size() <= MAX_LINE:
		return Time.get_ticks_msec() - peer.since > PEER_TIMEOUT_MSEC
	if end < 0 or end > MAX_LINE:
		_reply(peer, null, _error("too_long", "a request is one line of at most %d bytes" % MAX_LINE))
		return true
	_answer(peer, peer.received.slice(0, end).get_string_from_utf8())
	return false


func _answer(peer: Peer, line: String) -> void:
	_busy = true
	await _handle(peer, line)
	_busy = false
	_close(peer)


func _handle(peer: Peer, line: String) -> void:
	var json := JSON.new()  # JSON.parse_string would print the line's error to the log
	if json.parse(line) != OK or not json.data is Dictionary:
		return _reply(peer, null, _error("bad_request", "expected one JSON object"))
	var request: Dictionary = json.data
	# Digests are compared, so the time taken says nothing about how much of a guessed token was right.
	var token: Variant = request.get("token")
	if not token is String or (token as String).sha256_buffer() != _token:
		return _reply(peer, null, _error("bad_token", "this editor needs its session token"))
	var id: Variant = request.get("id")
	request.erase("token")
	request.erase("id")
	var result: Variant = await _session.call(&"handle", request)
	if not result is Dictionary or (result as Dictionary).is_empty():  # a script error ends a function early
		result = _error("op_failed", "the operation stopped on a script error: see the editor's log")
	_reply(peer, id, result)


func _reply(peer: Peer, id: Variant, result: Dictionary) -> void:
	var message := {"id": id, "ok": not result.has("error")}
	message.merge(result if result.has("error") else {"result": result})
	peer.stream.put_data((JSON.stringify(message, "", true, true) + "\n").to_utf8_buffer())


static func _error(code: String, message: String) -> Dictionary:
	return {"error": {"code": code, "message": message}}
