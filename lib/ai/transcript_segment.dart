/// One timed word, or piece of a word, within a [TranscriptSegment].
class TranscriptWord {
  const TranscriptWord({
    required this.text,
    required this.startMs,
    required this.endMs,
  });

  final String text;
  final int startMs;
  final int endMs;

  Map<String, dynamic> toJson() => {
    'text': text,
    'start_ms': startMs,
    'end_ms': endMs,
  };

  factory TranscriptWord.fromJson(Map<String, dynamic> json) => TranscriptWord(
    text: json['text'] is String ? json['text'] as String : '',
    startMs: (json['start_ms'] as num?)?.toInt() ?? 0,
    endMs: (json['end_ms'] as num?)?.toInt() ?? 0,
  );
}

/// Decodes a per-word list, tolerating a missing key (old stored segments).
List<TranscriptWord> decodeTranscriptWords(Object? value) {
  if (value is! List) return const [];
  final words = <TranscriptWord>[];
  for (final entry in value) {
    if (entry is! Map) continue;
    try {
      words.add(TranscriptWord.fromJson(Map<String, dynamic>.from(entry)));
    } catch (_) {
      // Skip malformed word entries.
    }
  }
  return words;
}

/// One structured transcript segment with timing.
///
/// This is the canonical representation the transcript view, the AI summary,
/// the Excel export and tap-to-seek all read from.
class TranscriptSegment {
  const TranscriptSegment({
    required this.id,
    required this.startMs,
    required this.endMs,
    required this.speaker,
    required this.text,
    this.words = const [],
  });

  /// Stable, 0-based segment id within a recording. Must never change once
  /// assigned — the summary cites evidence by this id.
  final int id;

  final int startMs;
  final int endMs;

  /// Provider speaker id (e.g. Soniox `speaker` number), empty when unknown.
  final String speaker;

  final String text;

  /// Soniox tokens, often only pieces of words; see [segmentWords] for whole
  /// words. Empty for legacy/plain-text segments.
  final List<TranscriptWord> words;

  /// Whether the words were timed by the provider. Without this the time of a
  /// word is only an estimate.
  bool get hasWordTimes => words.any((w) => w.endMs > w.startMs);

  Map<String, dynamic> toJson() => {
    'id': id,
    'start_ms': startMs,
    'end_ms': endMs,
    'speaker': speaker,
    'text': text,
    'words': [for (final w in words) w.toJson()],
  };

  factory TranscriptSegment.fromJson(Map<String, dynamic> json) =>
      TranscriptSegment(
        id: (json['id'] as num?)?.toInt() ?? 0,
        startMs: (json['start_ms'] as num?)?.toInt() ?? 0,
        endMs: (json['end_ms'] as num?)?.toInt() ?? 0,
        speaker: json['speaker'] is String ? json['speaker'] as String : '',
        text: json['text'] is String ? json['text'] as String : '',
        words: decodeTranscriptWords(json['words']),
      );

  TranscriptSegment copyWith({
    int? startMs,
    int? endMs,
    String? text,
    List<TranscriptWord>? words,
  }) => TranscriptSegment(
    id: id,
    startMs: startMs ?? this.startMs,
    endMs: endMs ?? this.endMs,
    speaker: speaker,
    text: text ?? this.text,
    words: words ?? this.words,
  );
}

/// Shared timestamp formatter: `[mm:ss]` under an hour, `[hh:mm:ss]` at/over.
String formatTimestampMs(int ms) {
  final totalSec = ms < 0 ? 0 : ms ~/ 1000;
  final h = totalSec ~/ 3600;
  final m = (totalSec % 3600) ~/ 60;
  final s = totalSec % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '[${two(h)}:${two(m)}:${two(s)}]' : '[${two(m)}:${two(s)}]';
}

int? _intField(Map token, String key) {
  final v = token[key];
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) {
    final d = double.tryParse(v.trim());
    if (d != null) return d.round();
    return int.tryParse(v.trim());
  }
  return null;
}

/// Extracts a word's start/end time (ms) from a Soniox token, tolerating the
/// timing under a top-level `start_ms`/`start`/`start_time` key or a nested
/// `timestamps` object.
int? _tokenTime(Map token, String field) {
  final isStart = field == 'start_ms';
  final alt = isStart ? 'start' : 'end';
  final altTime = isStart ? 'start_time' : 'end_time';
  final direct =
      _intField(token, field) ?? _intField(token, alt) ?? _intField(token, altTime);
  if (direct != null) return direct;
  final ts = token['timestamps'];
  if (ts is Map) {
    final m = Map<String, dynamic>.from(ts);
    return _intField(m, field) ?? _intField(m, alt);
  }
  return null;
}

/// Build structured segments from Soniox tokens, preserving per-token timing.
///
/// Tokens are grouped by speaker change and `<end>` (utterance/sentence) breaks.
/// Translation tokens are ignored (the app displays the source transcript).
List<TranscriptSegment> buildTranscriptSegments(Iterable<dynamic> tokens) {
  final segments = <TranscriptSegment>[];
  String? currentSpeaker;
  final textBuf = StringBuffer();
  final wordBuf = <TranscriptWord>[];
  int? segStartMs;
  int? segEndMs;
  var segId = 0;

  void flush() {
    final text = textBuf.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) {
      wordBuf.clear();
      return;
    }
    segments.add(
      TranscriptSegment(
        id: segId++,
        startMs: segStartMs ?? 0,
        endMs: segEndMs ?? segStartMs ?? 0,
        speaker: currentSpeaker ?? '',
        text: text,
        words: List.of(wordBuf),
      ),
    );
    textBuf.clear();
    wordBuf.clear();
    segStartMs = null;
    segEndMs = null;
  }

  for (final token in tokens) {
    if (token is! Map) continue;
    if (token['translation_status'] == 'translation') continue;

    final text = '${token['text'] ?? ''}';
    if (text.isEmpty) continue;
    if (RegExp(r'^<end>$', caseSensitive: false).hasMatch(text.trim())) {
      flush();
      continue;
    }

    final startMs = _tokenTime(token, 'start_ms');
    final endMs = _tokenTime(token, 'end_ms');
    final rawSpeaker = token['speaker'];
    final speaker = rawSpeaker == null ? '' : '$rawSpeaker'.trim();
    if (speaker.isNotEmpty && speaker != currentSpeaker) {
      flush();
      currentSpeaker = speaker;
    } else if (currentSpeaker == null && speaker.isNotEmpty) {
      currentSpeaker = speaker;
    }
    if (textBuf.isEmpty) segStartMs = startMs;
    if (endMs != null) segEndMs = endMs;
    textBuf.write(text);
    wordBuf.add(
      TranscriptWord(
        text: text.trim(),
        startMs: startMs ?? segStartMs ?? 0,
        endMs: endMs ?? startMs ?? 0,
      ),
    );
  }
  flush();
  return segments;
}

final RegExp _wordChar = RegExp(r'[\p{L}\p{N}\p{M}]', unicode: true);

/// Scripts written without spaces between words.
final RegExp _unspacedChar = RegExp(
  r'[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}'
  r'\p{Script=Thai}\p{Script=Lao}\p{Script=Khmer}\p{Script=Myanmar}]',
  unicode: true,
);

final Expando<List<TranscriptWord>> _segmentWords = Expando();

/// Splits [segment]'s text into whole words with their times, for colouring
/// the word being played. The texts joined together are exactly
/// [TranscriptSegment.text], and each word lasts until the next one starts.
///
/// Soniox times pieces of words ("rec", "ord", "ing") and the text may have
/// been corrected since, so the pieces are matched to the text by their
/// letters. Without pieces the words are spread over the segment by length.
/// Returns empty when there is no usable timing at all.
List<TranscriptWord> segmentWords(TranscriptSegment segment) =>
    _segmentWords[segment] ??= _buildSegmentWords(segment);

List<TranscriptWord> _buildSegmentWords(TranscriptSegment segment) {
  final text = segment.text;
  final pieces = segment.hasWordTimes
      ? segment.words
      : const <TranscriptWord>[];
  final endMs = pieces.isEmpty || segment.endMs > pieces.last.startMs
      ? segment.endMs
      : pieces.last.endMs;
  if (text.trim().isEmpty || endMs <= segment.startMs) return const [];

  final pieceAt = _matchPieces(text, pieces);
  final starts = <int>[0];
  int? piece;
  for (var i = 0; i < text.length; i++) {
    final next = pieceAt[i];
    if (i > 0) {
      final afterSpace = text[i - 1].trim().isEmpty && text[i].trim().isNotEmpty;
      // Text without spaces is split where the pieces are.
      final newPiece =
          next != null &&
          piece != null &&
          next != piece &&
          (_unspacedChar.hasMatch(text[i]) ||
              _unspacedChar.hasMatch(text[i - 1]));
      if (afterSpace || newPiece) starts.add(i);
    }
    piece = next ?? piece;
  }

  // Word start times; null where the text has a word that was not matched.
  final times = <int?>[
    for (var w = 0; w < starts.length; w++)
      () {
        final end = w + 1 < starts.length ? starts[w + 1] : text.length;
        for (var i = starts[w]; i < end; i++) {
          if (pieceAt[i] != null) return pieces[pieceAt[i]!].startMs;
        }
        return null;
      }(),
  ];
  times[0] ??= segment.startMs;
  for (var w = 1; w < times.length; w++) {
    if (times[w] != null) continue;
    var next = w;
    while (next < times.length && times[next] == null) {
      next++;
    }
    final from = times[w - 1]!;
    final to = next < times.length ? times[next]! : endMs;
    final toChar = next < starts.length ? starts[next] : text.length;
    times[w] =
        from +
        ((to - from) *
                (starts[w] - starts[w - 1]) /
                (toChar - starts[w - 1]))
            .round();
  }
  return [
    for (var w = 0; w < starts.length; w++)
      TranscriptWord(
        text: text.substring(
          starts[w],
          w + 1 < starts.length ? starts[w + 1] : text.length,
        ),
        startMs: times[w]!,
        endMs: w + 1 < times.length ? times[w + 1]! : endMs,
      ),
  ];
}

final Expando<Map<int, List<TranscriptSegment>>> _readingParts = Expando();
final RegExp _sentenceEnd = RegExp(r'[.!?。！？…]["”’)\]]*\s*$');

final RegExp _clauseEnd = RegExp(r'[.!?。！？…,;:，、；：]["”’)\]]*\s*$');

/// Splits a long [segment], such as a monologue, into paragraphs short enough
/// to read and follow on screen, preferably where a sentence ends. The larger
/// the text is shown ([scale]), the shorter they are. The parts keep the id of
/// [segment], which other data refers to.
List<TranscriptSegment> readingParts(
  TranscriptSegment segment, {
  double scale = 1,
}) {
  final most = (240 / scale).round();
  final parts = _readingParts[segment] ??= {};
  return parts[most] ??= _buildReadingParts(segment, most);
}

/// The room [text] takes up: Chinese and similar characters are twice as wide.
int _textWidth(String text) =>
    text.length + _unspacedChar.allMatches(text).length;

List<TranscriptSegment> _buildReadingParts(
  TranscriptSegment segment,
  int most,
) {
  final enough = most ~/ 2;
  if (_textWidth(segment.text) <= most) return [segment];
  final words = segmentWords(segment);
  if (words.isEmpty) return [segment];

  final parts = <TranscriptSegment>[];
  var from = 0;
  var length = 0;
  for (var w = 0; w < words.length; w++) {
    length += _textWidth(words[w].text);
    final last = w == words.length - 1;
    final full = !last && length + _textWidth(words[w + 1].text) > most;
    if (!last &&
        !full &&
        !(length >= enough && _sentenceEnd.hasMatch(words[w].text))) {
      continue;
    }
    if (full && !_sentenceEnd.hasMatch(words[w].text)) {
      // Too long for one paragraph: go back to the last comma or so.
      var cut = length;
      for (var back = w; back > from && cut >= enough ~/ 2; back--) {
        if (_clauseEnd.hasMatch(words[back].text)) {
          w = back;
          break;
        }
        cut -= _textWidth(words[back].text);
      }
    }
    final part = words.sublist(from, w + 1);
    parts.add(
      segment.copyWith(
        startMs: part.first.startMs,
        endMs: part.last.endMs,
        text: part.map((word) => word.text).join().trim(),
        words: segment.hasWordTimes ? part : const [],
      ),
    );
    from = w + 1;
    length = 0;
  }
  return parts;
}

/// For each character of [text], the index of the piece it came from, or null.
/// Follows both in order, skipping over words that were removed or changed.
List<int?> _matchPieces(String text, List<TranscriptWord> pieces) {
  final result = List<int?>.filled(text.length, null);
  final said = <(String, int)>[
    for (var p = 0; p < pieces.length; p++)
      for (final c in pieces[p].text.split(''))
        if (_wordChar.hasMatch(c)) (c.toLowerCase(), p),
  ];
  final shown = <(String, int)>[
    for (var i = 0; i < text.length; i++)
      if (_wordChar.hasMatch(text[i])) (text[i].toLowerCase(), i),
  ];

  bool matches(int s, int t) {
    if (s >= said.length || t >= shown.length) return false;
    for (var k = 0; k < 4; k++) {
      if (s + k >= said.length || t + k >= shown.length) return true;
      if (said[s + k].$1 != shown[t + k].$1) return false;
    }
    return true;
  }

  var s = 0;
  var t = 0;
  while (s < said.length && t < shown.length) {
    if (said[s].$1 == shown[t].$1) {
      result[shown[t++].$2] = said[s++].$2;
      continue;
    }
    var found = false;
    for (var skip = 1; skip <= 80 && !found; skip++) {
      for (var ds = skip; ds >= 0 && !found; ds--) {
        if (matches(s + ds, t + skip - ds)) {
          s += ds;
          t += skip - ds;
          found = true;
        }
      }
    }
    if (!found) {
      s++;
      t++;
    }
  }
  return result;
}

/// Display label for a provider speaker id, preferring the user's own name.
/// Empty when the speaker is unknown.
String speakerLabel(String speaker, [Map<String, String> names = const {}]) {
  if (speaker.isEmpty) return '';
  final name = names[speaker]?.trim();
  return name == null || name.isEmpty ? 'Speaker $speaker' : name;
}

/// Render segments as `[timestamp] Speaker N: text` lines (the cleaned text).
String renderSegmentsText(List<TranscriptSegment> segments) => segments
    .map((s) {
      final ts = formatTimestampMs(s.startMs);
      final speaker = s.speaker.isEmpty ? '' : 'Speaker ${s.speaker}: ';
      return '$ts $speaker${s.text}';
    })
    .join('\n');

/// Build minimal segments (no timing) from legacy plain-text transcripts so
/// recordings saved before structured segments can still be summarized and
/// shown with timestamps. When [durationMs] is provided, timestamps are
/// distributed evenly across the recording's elapsed time.
List<TranscriptSegment> segmentsFromPlainText(String text, {int durationMs = 0}) {
  final lines = <(String, String)>[];
  for (final line in text.split(RegExp(r'\n+'))) {
    final t = line.trim();
    if (t.isEmpty) continue;
    final m = RegExp(
      r'^(?:\[\d{1,2}:\d{2}(?::\d{2})?\]\s*)?Speaker\s+([^\s:]+):\s*(.*)$',
    ).firstMatch(t);
    if (m != null && (m.group(2) ?? '').trim().isNotEmpty) {
      lines.add((m.group(1)!.trim(), m.group(2)!.trim()));
    } else {
      lines.add(('', t));
    }
  }
  final perLine = lines.isEmpty || durationMs <= 0 ? 0 : durationMs ~/ lines.length;
  return [
    for (var i = 0; i < lines.length; i++)
      TranscriptSegment(
        id: i,
        startMs: durationMs > 0 ? i * perLine : 0,
        endMs: durationMs > 0 ? (i + 1) * perLine : 0,
        speaker: lines[i].$1,
        text: lines[i].$2,
      ),
  ];
}

List<TranscriptSegment> decodeTranscriptSegments(Object? value) {
  if (value is! List) return const [];
  final segments = <TranscriptSegment>[];
  for (final entry in value) {
    if (entry is! Map) continue;
    try {
      segments.add(
        TranscriptSegment.fromJson(Map<String, dynamic>.from(entry)),
      );
    } catch (_) {
      // Skip malformed segment entries.
    }
  }
  return segments;
}

