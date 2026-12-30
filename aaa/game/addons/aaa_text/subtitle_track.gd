class_name AaaSubtitleTrack
extends Resource
## Timed subtitle and closed-caption track with SRT and WebVTT import, balanced line wrapping,
## Unicode right-to-left detection, and O(log N + k) zero-allocation active-cue queries.
##
## Cues are stored in parallel packed arrays sorted stably by start time (in seconds) alongside a
## running-maximum end-time prefix array so queries never scan the full track and never allocate
## on the hot path when using `fill_active()`.

const MAX_INPUT_BYTES := 16777216  # 16 MiB safety cap for untrusted subtitle files
const MAX_TIMESTAMP_HOUR_DIGITS := 6  # up to 999,999 hours (~114 years), prevents 64-bit int overflow
const DEFAULT_MAX_CHARS_PER_LINE := 42
const _VTT_SETTINGS := ["vertical", "line", "position", "size", "align", "region"]
const _SRT_POS_KEYS := ["X1", "X2", "Y1", "Y2"]
const _MARKUP_TAGS := ["i", "b", "u", "s", "v", "c", "lang", "ruby", "rt", "font", "span", "br"]

var _starts := PackedFloat64Array()
var _ends := PackedFloat64Array()
var _max_end_prefix := PackedFloat64Array()
var _speakers := PackedStringArray()
var _texts := PackedStringArray()
var _ids := PackedStringArray()
var _is_sound := PackedByteArray()
var _directions := PackedFloat32Array()
var _rtl := PackedByteArray()  # 0 = LTR, 1 = RTL
var _line_numbers := PackedInt32Array()
var _dirty := false


## Clears all cues from this track.
func clear() -> void:
	_starts.clear()
	_ends.clear()
	_max_end_prefix.clear()
	_speakers.clear()
	_texts.clear()
	_ids.clear()
	_is_sound.clear()
	_directions.clear()
	_rtl.clear()
	_line_numbers.clear()
	_dirty = false


## Appends a cue in seconds and returns its pre-sort index (call `finalize()` or query to sort).
func add_cue(
	start_sec: float,
	end_sec: float,
	text: String,
	speaker := "",
	is_sound := false,
	direction_deg := NAN,
	cue_id := "",
	line_number := 0,
) -> int:
	var idx := _starts.size()
	_starts.append(start_sec)
	_ends.append(end_sec)
	_speakers.append(speaker)
	_texts.append(text)
	_ids.append(cue_id)
	_is_sound.append(1 if is_sound else 0)
	_directions.append(direction_deg)
	var rtl_flag := 1 if (is_rtl_text(text) or is_rtl_text(speaker)) else 0
	_rtl.append(rtl_flag)
	_line_numbers.append(line_number)
	_dirty = true
	return idx


## Convenience wrapper for non-speech sound captions (e.g. "[distant thunder]") with optional azimuth in degrees.
func add_sound_cue(
	start_sec: float,
	end_sec: float,
	text: String,
	direction_deg := NAN,
	cue_id := "",
) -> int:
	return add_cue(start_sec, end_sec, text, "", true, direction_deg, cue_id, 0)


## Sorts cues stably by start time and builds the prefix-maximum end index for O(log N + k) queries.
func finalize() -> void:
	var n := _starts.size()
	if not _dirty and _max_end_prefix.size() == n:
		return
	var need_sort := false
	for i in range(1, n):
		if _starts[i] < _starts[i - 1]:
			need_sort = true
			break
	if need_sort:
		var order: Array[int] = []
		order.resize(n)
		for i in n:
			order[i] = i
		order.sort_custom(func(a: int, b: int) -> bool:
			if _starts[a] != _starts[b]:
				return _starts[a] < _starts[b]
			return a < b)
		var n_starts := PackedFloat64Array()
		var n_ends := PackedFloat64Array()
		var n_speakers := PackedStringArray()
		var n_texts := PackedStringArray()
		var n_ids := PackedStringArray()
		var n_sound := PackedByteArray()
		var n_dirs := PackedFloat32Array()
		var n_rtl := PackedByteArray()
		var n_lines := PackedInt32Array()
		n_starts.resize(n)
		n_ends.resize(n)
		n_speakers.resize(n)
		n_texts.resize(n)
		n_ids.resize(n)
		n_sound.resize(n)
		n_dirs.resize(n)
		n_rtl.resize(n)
		n_lines.resize(n)
		for i in n:
			var src := order[i]
			n_starts[i] = _starts[src]
			n_ends[i] = _ends[src]
			n_speakers[i] = _speakers[src]
			n_texts[i] = _texts[src]
			n_ids[i] = _ids[src]
			n_sound[i] = _is_sound[src]
			n_dirs[i] = _directions[src]
			n_rtl[i] = _rtl[src]
			n_lines[i] = _line_numbers[src]
		_starts = n_starts
		_ends = n_ends
		_speakers = n_speakers
		_texts = n_texts
		_ids = n_ids
		_is_sound = n_sound
		_directions = n_dirs
		_rtl = n_rtl
		_line_numbers = n_lines
	_max_end_prefix.resize(n)
	var running := -INF
	for i in n:
		if _ends[i] > running:
			running = _ends[i]
		_max_end_prefix[i] = running
	_dirty = false


func cue_count() -> int:
	return _starts.size()


func get_cue(index: int) -> Dictionary:
	if _dirty:
		finalize()
	return {
		"id": _ids[index],
		"start": _starts[index],
		"end": _ends[index],
		"speaker": _speakers[index],
		"text": _texts[index],
		"is_sound": _is_sound[index] != 0,
		"direction_deg": _directions[index],
		"rtl": _rtl[index] != 0,
		"line": _line_numbers[index],
	}


## Zero-allocation active-cue query into a caller-owned buffer. Writes cue indices active at `time_sec`
## (`start <= time_sec < end`) in ascending cue order, keeping the newest entries if more than `out_indices.size()`
## overlap. Uses custom `ends` / `max_prefix` arrays when provided (for reading-speed extensions).
## When `skip_sound` is true, non-speech sound cues are skipped before counting toward `out_indices.size()`.
func fill_active(
	time_sec: float,
	out_indices: PackedInt32Array,
	ends_override: PackedFloat64Array = PackedFloat64Array(),
	prefix_override: PackedFloat64Array = PackedFloat64Array(),
	skip_sound := false,
) -> int:
	if _dirty:
		finalize()
	var n := _starts.size()
	var cap := out_indices.size()
	if n == 0 or cap == 0 or is_nan(time_sec):
		return 0
	var ends := ends_override if ends_override.size() == n else _ends
	var prefix := prefix_override if prefix_override.size() == n else _max_end_prefix
	var hi := _upper_bound_starts(time_sec) - 1
	if hi < 0 or prefix[hi] <= time_sec:
		return 0
	var count := 0
	var i := hi
	while i >= 0 and prefix[i] > time_sec:
		if ends[i] > time_sec and (not skip_sound or _is_sound[i] == 0):
			if count < cap:
				out_indices[count] = i
				count += 1
			else:
				break
		i -= 1
	# Reverse in place so output is ordered oldest-first (ascending cue index).
	var left := 0
	var right := count - 1
	while left < right:
		var tmp := out_indices[left]
		out_indices[left] = out_indices[right]
		out_indices[right] = tmp
		left += 1
		right -= 1
	return count


## Convenience active-cue query returning a fresh PackedInt32Array of active cue indices.
func query_active(time_sec: float, max_results := 32) -> PackedInt32Array:
	var buf := PackedInt32Array()
	buf.resize(maxi(1, max_results))
	var count := fill_active(time_sec, buf)
	buf.resize(count)
	return buf


## Computes the half-open time window `[win_start, win_end)` around `time_sec` in which the active cue set
## cannot change, stored into `out_window` (length >= 2) with zero heap allocation.
func fill_constancy_window(
	time_sec: float,
	active_indices: PackedInt32Array,
	active_count: int,
	out_window: PackedFloat64Array,
	ends_override: PackedFloat64Array = PackedFloat64Array(),
	prefix_override: PackedFloat64Array = PackedFloat64Array(),
) -> void:
	if is_nan(time_sec):
		out_window[0] = INF
		out_window[1] = -INF
		return
	if _dirty:
		finalize()
	var n := _starts.size()
	var ends := ends_override if ends_override.size() == n else _ends
	var prefix := prefix_override if prefix_override.size() == n else _max_end_prefix
	var win_start := -INF
	var win_end := INF
	var next_idx := _upper_bound_starts(time_sec)
	if next_idx < n:
		win_end = _starts[next_idx]
	if next_idx > 0:
		win_start = _starts[next_idx - 1]
	for k in active_count:
		var idx := active_indices[k]
		if _starts[idx] > win_start:
			win_start = _starts[idx]
		if ends[idx] < win_end:
			win_end = ends[idx]
	# Guard backward seeks past recently ended cues; if the 32-step cap stops while earlier cues still
	# end after `win_start`, clamp `win_start = time_sec` so any backward seek re-queries safely.
	var scan := next_idx - 1
	var steps := 0
	while scan >= 0 and steps < 32:
		var e := ends[scan]
		if e <= time_sec and e > win_start:
			win_start = e
		if prefix[scan] <= win_start:
			break
		scan -= 1
		steps += 1
	if scan >= 0 and prefix[scan] > win_start:
		win_start = maxf(win_start, time_sec)
	out_window[0] = win_start
	out_window[1] = win_end


func _upper_bound_starts(time_sec: float) -> int:
	var lo := 0
	var hi := _starts.size()
	while lo < hi:
		var mid := (lo + hi) >> 1
		if _starts[mid] <= time_sec:
			lo = mid + 1
		else:
			hi = mid
	return lo


## Loads and parses an SRT or WebVTT file from disk (`format` = "auto", "srt", or "vtt").
## Returns `{"ok": true, "track": AaaSubtitleTrack, "cue_count": int, "format": String}` or
## `{"ok": false, "code": String, "line": int, "message": String}` with a 1-based line number.
static func load_file(path: String, format := "auto") -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _err("io_error", 0, "cannot open subtitle file: %s" % path)
	var byte_len := file.get_length()
	if byte_len > MAX_INPUT_BYTES:
		file.close()
		return _err("file_too_large", 0, "subtitle file exceeds %d bytes" % MAX_INPUT_BYTES)
	var text := file.get_as_text()
	file.close()
	var fmt := format.to_lower()
	if fmt == "auto":
		var ext := path.get_extension().to_lower()
		if ext == "vtt":
			fmt = "vtt"
		elif ext == "srt":
			fmt = "srt"
	return parse_text(text, fmt)


static func load_srt(path: String) -> Dictionary:
	return load_file(path, "srt")


static func load_vtt(path: String) -> Dictionary:
	return load_file(path, "vtt")


static func parse_text(text: String, format := "auto") -> Dictionary:
	var cleaned := _strip_bom_and_normalize(text)
	var fmt := format.to_lower()
	if fmt == "auto":
		var first := cleaned.get_slice("\n", 0).strip_edges()
		fmt = "vtt" if first.begins_with("WEBVTT") else "srt"
	if fmt == "vtt":
		return parse_vtt(cleaned)
	if fmt == "srt":
		return parse_srt(cleaned)
	return _err("unknown_format", 1, "unsupported subtitle format: %s" % format)


## Parses SubRip (SRT) text. Rejects malformed indices, timestamps, ranges, or empty cues with 1-based line numbers.
static func parse_srt(raw_text: String) -> Dictionary:
	var text := _strip_bom_and_normalize(raw_text)
	if text.strip_edges().is_empty():
		return _err("empty_input", 1, "SRT input is empty")
	var lines := text.split("\n")
	var track := AaaSubtitleTrack.new()
	var i := 0
	var n := lines.size()
	while i < n:
		while i < n and lines[i].strip_edges().is_empty():
			i += 1
		if i >= n:
			break
		var first_line := lines[i].strip_edges()
		var cue_id := ""
		var timing_line_idx := i
		if first_line.find("-->") == -1:
			if not _is_unsigned_digits(first_line):
				return _err("bad_index", i + 1, "expected numeric cue index, got '%s'" % first_line)
			cue_id = first_line
			i += 1
			if i >= n or lines[i].strip_edges().is_empty():
				return _err("missing_timing", i, "cue index '%s' has no timing line" % cue_id)
			timing_line_idx = i
		var timing_res := _parse_timing_line(lines[timing_line_idx], timing_line_idx + 1, false)
		if not bool(timing_res["ok"]):
			return timing_res
		i = timing_line_idx + 1
		var body_lines := PackedStringArray()
		while i < n and not lines[i].strip_edges().is_empty():
			body_lines.append(lines[i])
			i += 1
		if body_lines.is_empty():
			return _err("empty_cue", timing_line_idx + 1, "cue has no text lines")
		var payload := _decode_payload("\n".join(body_lines), false)
		track.add_cue(
			float(timing_res["start"]),
			float(timing_res["end"]),
			String(payload["text"]),
			String(payload["speaker"]),
			bool(payload["is_sound"]),
			float(payload["direction_deg"]),
			cue_id,
			timing_line_idx + 1,
		)
	if track.cue_count() == 0:
		return _err("empty_input", 1, "SRT input contains no cues")
	track.finalize()
	return {"ok": true, "track": track, "cue_count": track.cue_count(), "format": "srt"}


## Parses W3C WebVTT text. Requires a valid WEBVTT header on line 1, supports NOTE/STYLE/REGION blocks,
## `<v Speaker>` voice spans, `<c.sfx>` sound captions, and optional cue settings.
static func parse_vtt(raw_text: String) -> Dictionary:
	var text := _strip_bom_and_normalize(raw_text)
	if text.strip_edges().is_empty():
		return _err("empty_input", 1, "WebVTT input is empty")
	var lines := text.split("\n")
	var header := lines[0]
	var valid_header := (
		header == "WEBVTT"
		or header.begins_with("WEBVTT ")
		or header.begins_with("WEBVTT\t")
	)
	if not valid_header:
		return _err("missing_header", 1, "WebVTT must start with 'WEBVTT' on line 1")
	var i := 1
	var n := lines.size()
	# Skip optional header metadata lines until the first blank line.
	while i < n and not lines[i].strip_edges().is_empty():
		if lines[i].find("-->") != -1:
			return _err("missing_blank_line", i + 1, "expected blank line after WEBVTT header before cue")
		i += 1
	var track := AaaSubtitleTrack.new()
	while i < n:
		while i < n and lines[i].strip_edges().is_empty():
			i += 1
		if i >= n:
			break
		var first := lines[i].strip_edges()
		if _is_vtt_block_keyword(first, "NOTE") or _is_vtt_block_keyword(first, "STYLE") or _is_vtt_block_keyword(first, "REGION"):
			var is_meta := not _is_vtt_block_keyword(first, "NOTE")
			i += 1
			while i < n and not lines[i].strip_edges().is_empty():
				if is_meta and lines[i].find("-->") != -1:
					return _err("bad_block", i + 1, "timing separator inside STYLE/REGION block")
				i += 1
			continue
		var cue_id := ""
		var timing_line_idx := i
		if first.find("-->") == -1:
			cue_id = first
			i += 1
			if i >= n or lines[i].strip_edges().is_empty():
				return _err("missing_timing", timing_line_idx + 1, "cue identifier '%s' has no timing line" % cue_id)
			timing_line_idx = i
		var timing_res := _parse_timing_line(lines[timing_line_idx], timing_line_idx + 1, true)
		if not bool(timing_res["ok"]):
			return timing_res
		i = timing_line_idx + 1
		var body_lines := PackedStringArray()
		while i < n and not lines[i].strip_edges().is_empty():
			body_lines.append(lines[i])
			i += 1
		if body_lines.is_empty():
			return _err("empty_cue", timing_line_idx + 1, "cue has no text lines")
		var payload := _decode_payload("\n".join(body_lines), true)
		track.add_cue(
			float(timing_res["start"]),
			float(timing_res["end"]),
			String(payload["text"]),
			String(payload["speaker"]),
			bool(payload["is_sound"]),
			float(payload["direction_deg"]),
			cue_id,
			timing_line_idx + 1,
		)
	track.finalize()
	return {"ok": true, "track": track, "cue_count": track.cue_count(), "format": "vtt"}


## Balanced deterministic word wrap guaranteeing no output line exceeds `max_chars` characters.
## Hard-breaks any single token longer than `max_chars` so the bound is strictly enforced.
static func wrap_lines(text: String, max_chars := DEFAULT_MAX_CHARS_PER_LINE) -> PackedStringArray:
	var limit := maxi(1, max_chars)
	var out := PackedStringArray()
	var paragraphs := _strip_bom_and_normalize(text).split("\n")
	for para in paragraphs:
		var words := _split_words(para)
		if words.is_empty():
			continue
		var tokens := PackedStringArray()
		for w in words:
			if w.length() <= limit:
				tokens.append(w)
			else:
				var pos := 0
				while pos < w.length():
					tokens.append(w.substr(pos, mini(limit, w.length() - pos)))
					pos += limit
		var total_len := 0
		for idx in tokens.size():
			total_len += tokens[idx].length() + (1 if idx > 0 else 0)
		if total_len <= limit:
			out.append(" ".join(tokens))
			continue
		# Estimate balanced target width so multi-line captions avoid ragged short trailing lines.
		var greedy_lines := _greedy_wrap(tokens, limit)
		var target := mini(limit, ceili(float(total_len) / float(maxi(1, greedy_lines.size()))) + 2)
		var balanced := _greedy_wrap(tokens, target)
		var chosen := balanced if balanced.size() <= greedy_lines.size() else greedy_lines
		for line in chosen:
			out.append(line)
	return out


## Detects right-to-left base direction from the first strong directional Unicode character (UAX #9 P2/P3).
static func is_rtl_text(text: String) -> bool:
	var n := text.length()
	for i in n:
		var cp := text.unicode_at(i)
		if cp == 0x200F or cp == 0x202B or cp == 0x202E or cp == 0x2067:
			return true
		if cp == 0x200E or cp == 0x202A or cp == 0x202D or cp == 0x2066:
			return false
		if (
			(cp >= 0x0590 and cp <= 0x08FF)
			or (cp >= 0xFB1D and cp <= 0xFDFF)
			or (cp >= 0xFE70 and cp <= 0xFEFC)
		):
			return true
		if (
			(cp >= 0x0041 and cp <= 0x005A)
			or (cp >= 0x0061 and cp <= 0x007A)
			or (cp >= 0x00C0 and cp <= 0x02AF)
			or (cp >= 0x0370 and cp <= 0x052F)
			or (cp >= 0x0900 and cp <= 0x1FFF)
			or (cp >= 0x3040 and cp <= 0x9FFF)
			or (cp >= 0xAC00 and cp <= 0xD7AF)
		):
			return false
	return false


static func _greedy_wrap(tokens: PackedStringArray, limit: int) -> PackedStringArray:
	var lines := PackedStringArray()
	var current := ""
	for tok in tokens:
		if current.is_empty():
			current = tok
		elif current.length() + 1 + tok.length() <= limit:
			current += " " + tok
		else:
			lines.append(current)
			current = tok
	if not current.is_empty():
		lines.append(current)
	return lines


static func _split_words(line: String) -> PackedStringArray:
	var words := PackedStringArray()
	var normalized := line.replace("\t", " ")
	for part in normalized.split(" ", false):
		if not part.is_empty():
			words.append(part)
	return words


static func _strip_bom_and_normalize(raw: String) -> String:
	var s := raw
	if not s.is_empty() and s.unicode_at(0) == 0xFEFF:
		s = s.substr(1)
	if s.find("\r") != -1:
		s = s.replace("\r\n", "\n").replace("\r", "\n")
	return s


static func _is_vtt_block_keyword(line: String, keyword: String) -> bool:
	return line == keyword or line.begins_with(keyword + " ") or line.begins_with(keyword + "\t")


static func _is_unsigned_digits(s: String) -> bool:
	if s.is_empty():
		return false
	for i in s.length():
		var cp := s.unicode_at(i)
		if cp < 48 or cp > 57:
			return false
	return true


static func _parse_timing_line(raw_line: String, line_num: int, is_vtt: bool) -> Dictionary:
	var line := raw_line.strip_edges()
	var sep := line.find("-->")
	if sep == -1:
		return _err("missing_timing", line_num, "expected '-->' in cue timing line")
	var left := line.substr(0, sep).strip_edges()
	var right_all := line.substr(sep + 3).strip_edges()
	var right_tokens := _split_words(right_all)
	if right_tokens.is_empty():
		return _err("bad_timestamp", line_num, "missing end timestamp")
	var start_res := _parse_timestamp(left, line_num, is_vtt)
	if not bool(start_res["ok"]):
		return start_res
	var end_res := _parse_timestamp(right_tokens[0], line_num, is_vtt)
	if not bool(end_res["ok"]):
		return end_res
	for k in range(1, right_tokens.size()):
		var setting := right_tokens[k]
		var colon := setting.find(":")
		if colon <= 0 or colon == setting.length() - 1:
			return _err("bad_setting", line_num, "malformed cue setting '%s'" % setting)
		var key := setting.substr(0, colon)
		var allowed := _VTT_SETTINGS if is_vtt else _SRT_POS_KEYS
		if not (key in allowed):
			return _err("bad_setting", line_num, "unknown cue setting '%s'" % key)
	var start_sec := float(start_res["seconds"])
	var end_sec := float(end_res["seconds"])
	if end_sec <= start_sec:
		return _err("invalid_range", line_num, "cue end time %.3f must be greater than start %.3f" % [end_sec, start_sec])
	return {"ok": true, "start": start_sec, "end": end_sec}


static func _parse_timestamp(token: String, line_num: int, is_vtt: bool) -> Dictionary:
	var dec_char := "." if is_vtt else ","
	var dec_idx := token.find(dec_char)
	if dec_idx == -1:
		return _err("bad_timestamp", line_num, "timestamp '%s' missing '%s' millisecond separator" % [token, dec_char])
	var frac := token.substr(dec_idx + 1)
	if frac.length() != 3 or not _is_unsigned_digits(frac):
		return _err("bad_timestamp", line_num, "timestamp '%s' must have 3 millisecond digits" % token)
	var parts := token.substr(0, dec_idx).split(":")
	var hours := 0
	var minutes := 0
	var seconds := 0
	if parts.size() == 3:
		if parts[0].length() < 2 or parts[0].length() > MAX_TIMESTAMP_HOUR_DIGITS or parts[1].length() != 2 or parts[2].length() != 2:
			return _err("bad_timestamp", line_num, "malformed HH:MM:SS timestamp '%s'" % token)
		if not (_is_unsigned_digits(parts[0]) and _is_unsigned_digits(parts[1]) and _is_unsigned_digits(parts[2])):
			return _err("bad_timestamp", line_num, "non-digit field in timestamp '%s'" % token)
		hours = parts[0].to_int()
		minutes = parts[1].to_int()
		seconds = parts[2].to_int()
	elif is_vtt and parts.size() == 2:
		if parts[0].length() != 2 or parts[1].length() != 2:
			return _err("bad_timestamp", line_num, "malformed MM:SS timestamp '%s'" % token)
		if not (_is_unsigned_digits(parts[0]) and _is_unsigned_digits(parts[1])):
			return _err("bad_timestamp", line_num, "non-digit field in timestamp '%s'" % token)
		minutes = parts[0].to_int()
		seconds = parts[1].to_int()
	else:
		return _err("bad_timestamp", line_num, "invalid timestamp '%s'" % token)
	if minutes >= 60 or seconds >= 60:
		return _err("bad_timestamp", line_num, "minutes/seconds out of range in '%s'" % token)
	var total := float(hours * 3600 + minutes * 60 + seconds) + float(frac.to_int()) / 1000.0
	return {"ok": true, "seconds": total}


static func _decode_payload(raw_body: String, is_vtt: bool) -> Dictionary:
	var speaker := ""
	var is_sound := false
	var direction_deg := NAN
	var s := raw_body.strip_edges()
	# Extract WebVTT <v Speaker> / <v.class Speaker> and <c.sfx> tags before stripping markup.
	if is_vtt:
		if s.begins_with("<v ") or s.begins_with("<v.") or s.begins_with("<v\t"):
			var close := s.find(">")
			if close != -1:
				var tag_inner := s.substr(2, close - 2)
				var sp := _find_first_ws(tag_inner)
				if sp != -1:
					speaker = tag_inner.substr(sp + 1).strip_edges()
				s = s.substr(close + 1)
		if _has_vtt_sfx_tag(s):
			is_sound = true
	s = _strip_markup(s)
	s = _decode_entities(s).strip_edges()
	# Optional SRT-style "Speaker: dialogue" prefix when no WebVTT voice span was present.
	if speaker.is_empty():
		var colon := s.find(": ")
		if colon > 0 and colon <= 32:
			var candidate := s.substr(0, colon)
			if _is_speaker_prefix(candidate):
				speaker = candidate.strip_edges()
				s = s.substr(colon + 2).strip_edges()
	# Detect sound captions enclosed in [...] or (...).
	if speaker.is_empty() and s.length() >= 3:
		if (s.begins_with("[") and s.ends_with("]")) or (s.begins_with("(") and s.ends_with(")")):
			is_sound = true
	return {"text": s, "speaker": speaker, "is_sound": is_sound, "direction_deg": direction_deg}


static func _is_speaker_prefix(candidate: String) -> bool:
	if candidate.find("\n") != -1 or candidate.begins_with("[") or candidate.begins_with("("):
		return false
	var has_letter := false
	for i in candidate.length():
		var cp := candidate.unicode_at(i)
		if cp == 46 or cp == 33 or cp == 63 or cp == 47 or cp == 91 or cp == 93:  # . ! ? / [ ]
			return false
		if (cp >= 65 and cp <= 90) or (cp >= 97 and cp <= 122) or cp >= 0x00C0:
			has_letter = true
	return has_letter


static func _find_first_ws(s: String) -> int:
	for i in s.length():
		var cp := s.unicode_at(i)
		if cp == 32 or cp == 9:
			return i
	return -1


static func _has_vtt_sfx_tag(s: String) -> bool:
	var pos := 0
	while true:
		var idx := s.find("<c.sfx", pos)
		if idx == -1:
			return false
		var after := idx + 6
		if after < s.length():
			var cp := s.unicode_at(after)
			if cp == 62 or cp == 46 or cp == 32 or cp == 9:  # '>' '.' ' ' '\t'
				return true
		pos = idx + 6
	return false


static func _is_markup_tag_inner(inner: String) -> bool:
	if inner.is_empty() or inner.find("<") != -1 or inner.find("\n") != -1:
		return false
	var start := 1 if inner.unicode_at(0) == 47 else 0  # optional '/'
	if start >= inner.length():
		return false
	var first_cp := inner.unicode_at(start)
	# WebVTT inline timestamp tag: <00:01.500> or <00:00:01.500>
	if start == 0 and first_cp >= 48 and first_cp <= 57:
		return inner.find(":") != -1 and inner.find(".") != -1
	var end := start
	while end < inner.length():
		var cp := inner.unicode_at(end)
		if (cp >= 65 and cp <= 90) or (cp >= 97 and cp <= 122):
			end += 1
		else:
			break
	if end == start:
		return false
	if end < inner.length():
		var sep := inner.unicode_at(end)
		if sep != 32 and sep != 9 and sep != 46 and sep != 61 and sep != 47:  # ' ' '\t' '.' '=' '/'
			return false
	return inner.substr(start, end - start).to_lower() in _MARKUP_TAGS


## O(L) chunked stripper removing only known SRT/WebVTT tags and SSA brace overrides while preserving
## ordinary prose containing `<` and `>` (such as comparisons like `a < b and c > d`).
static func _strip_markup(raw: String) -> String:
	if raw.find("<") == -1 and raw.find("{\\") == -1:
		return raw
	var parts := PackedStringArray()
	var n := raw.length()
	var chunk_start := 0
	var i := 0
	while i < n:
		var ch := raw.unicode_at(i)
		if ch == 60:  # '<'
			var close := raw.find(">", i + 1)
			if close != -1 and _is_markup_tag_inner(raw.substr(i + 1, close - i - 1)):
				if i > chunk_start:
					parts.append(raw.substr(chunk_start, i - chunk_start))
				i = close + 1
				chunk_start = i
				continue
		elif ch == 123 and i + 1 < n and raw.unicode_at(i + 1) == 92:  # '{\' SSA override
			var close_b := raw.find("}", i + 2)
			if close_b != -1:
				if i > chunk_start:
					parts.append(raw.substr(chunk_start, i - chunk_start))
				i = close_b + 1
				chunk_start = i
				continue
		i += 1
	if chunk_start == 0:
		return raw
	if chunk_start < n:
		parts.append(raw.substr(chunk_start, n - chunk_start))
	return "".join(parts)


static func _decode_entities(s: String) -> String:
	if s.find("&") == -1:
		return s
	return (
		s.replace("&nbsp;", " ")
		.replace("&lt;", "<")
		.replace("&gt;", ">")
		.replace("&lrm;", String.chr(0x200E))
		.replace("&rlm;", String.chr(0x200F))
		.replace("&amp;", "&")
	)


static func _err(code: String, line: int, message: String) -> Dictionary:
	return {"ok": false, "code": code, "line": line, "message": message}
