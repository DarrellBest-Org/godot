class_name AaaPackDebugView
extends PanelContainer
## Event-driven debug overlay showing mounted add-on packs, scopes, hashes and mount times (T18).
##
## Zero idle cost: defines neither ``_process`` nor ``_physics_process`` and explicitly disables both.
## Updates only when ``refresh()`` is called or when a bound ``AaaPackLoader`` emits a signal.
## Disconnects cleanly on ``_exit_tree`` and reconnects on ``_enter_tree``.

const PackLoader := preload("res://addons/aaa_packs/pack_loader.gd")

var _loader: PackLoader = null
var _connected: bool = false
var _header_label: Label = null
var _body_label: Label = null
var _status_label: Label = null


func _init() -> void:
	set_process(false)
	set_physics_process(false)
	var box := VBoxContainer.new()
	box.name = "PackDebugBox"
	add_child(box)

	_header_label = Label.new()
	_header_label.name = "Header"
	_header_label.text = "AAA Packs (unbound)"
	box.add_child(_header_label)

	_body_label = Label.new()
	_body_label.name = "Body"
	_body_label.text = "(no packs mounted)"
	box.add_child(_body_label)

	_status_label = Label.new()
	_status_label.name = "Status"
	_status_label.text = ""
	box.add_child(_status_label)


func _enter_tree() -> void:
	set_process(false)
	set_physics_process(false)
	_connect_loader()
	refresh()


func _exit_tree() -> void:
	_disconnect_loader()


## Binds this view to an ``AaaPackLoader`` (or ``null`` to unbind).
func bind(loader: PackLoader) -> void:
	if _loader == loader:
		refresh()
		return
	_disconnect_loader()
	_loader = loader
	if is_inside_tree():
		_connect_loader()
	refresh()


## Rebuilds the visible pack summary on demand without allocating per frame.
func refresh() -> void:
	if _header_label == null or _body_label == null or _status_label == null:
		return
	if _loader == null:
		_header_label.text = "AAA Packs (unbound)"
		_body_label.text = "(no packs mounted)"
		_status_label.text = ""
		return

	var packs: Array[Dictionary] = _loader.get_mounted_packs()
	var ver: String = _loader.game_version if not _loader.game_version.is_empty() else "any"
	_header_label.text = "AAA Packs: %d mounted (game %s, root %s)" % [packs.size(), ver, _loader.allowed_root]

	if packs.is_empty():
		_body_label.text = "(no packs mounted)"
	else:
		var lines: PackedStringArray = PackedStringArray()
		for i: int in range(packs.size()):
			var p: Dictionary = packs[i]
			var sha_short: String = String(p.get("archive_sha256", "")).substr(0, 12)
			lines.append(
				"%s v%s | %s | %d files | %d B | %.2f ms | %s"
				% [
					String(p.get("pack_id", "")),
					String(p.get("version", "")),
					String(p.get("allowed_folder", "")),
					int(p.get("entry_count", 0)),
					int(p.get("archive_size", 0)),
					float(p.get("load_ms", 0.0)),
					sha_short,
				]
			)
		_body_label.text = "\n".join(lines)

	var last_err: Dictionary = _loader.get_last_error()
	if last_err.is_empty():
		_status_label.text = "Status: OK"
	else:
		_status_label.text = "Last refused: %s (%s)" % [
			String(last_err.get("code", "")),
			String(last_err.get("error", "")),
		]


## Returns the combined text currently displayed, for headless checks and logs.
func summary_text() -> String:
	if _header_label == null or _body_label == null or _status_label == null:
		return ""
	return "%s\n%s\n%s" % [_header_label.text, _body_label.text, _status_label.text]


func _connect_loader() -> void:
	if _loader == null or _connected:
		return
	_loader.pack_mounted.connect(_on_pack_mounted)
	_loader.pack_rejected.connect(_on_pack_rejected)
	_loader.pack_unregistered.connect(_on_pack_unregistered)
	_connected = true


func _disconnect_loader() -> void:
	if _loader == null or not _connected:
		return
	if _loader.pack_mounted.is_connected(_on_pack_mounted):
		_loader.pack_mounted.disconnect(_on_pack_mounted)
	if _loader.pack_rejected.is_connected(_on_pack_rejected):
		_loader.pack_rejected.disconnect(_on_pack_rejected)
	if _loader.pack_unregistered.is_connected(_on_pack_unregistered):
		_loader.pack_unregistered.disconnect(_on_pack_unregistered)
	_connected = false


func _on_pack_mounted(_info: Dictionary) -> void:
	refresh()


func _on_pack_rejected(_manifest_path: String, _code: String, _message: String) -> void:
	refresh()


func _on_pack_unregistered(_pack_id: String) -> void:
	refresh()
