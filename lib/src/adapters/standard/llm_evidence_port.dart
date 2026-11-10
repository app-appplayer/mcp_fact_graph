/// LlmEvidencePort - structured evidence extraction with an injected LLM.
///
/// Turns raw text into evidence units (`kind`, `verbatim`, `emphasis`,
/// `confidence`, `entityHints`). The heuristic [EvidencePortAdapter] is the
/// fallback when the call fails or the reply cannot be read.
library;

import 'dart:convert';

import 'package:mcp_bundle/mcp_bundle.dart' as bundle;

import '../../domain/entities/scale.dart';
import '../../services/scale_reader.dart';
import 'evidence_port_adapter.dart';

const String _systemPrompt = '''
You split source text into evidence units. Reply with JSON only: an array of objects with these fields.
text (string, required): the unit, a faithful excerpt or a minimal paraphrase.
verbatim (boolean, required): true only when text is the source's exact words.
emphasis (boolean, optional): true when the source stressed the unit (repetition, intensifier, correction).
kind (string, required): one of decision, task, question, state, fact, insight.
confidence (number 0..1, required): how sure you are.
entityHints (array of strings, optional): names the unit is about.
Return [] when the text holds nothing worth keeping.''';

/// Implements `bundle.EvidencePort` with an LLM, falling back to heuristics.
class LlmEvidencePort implements bundle.ScaleAwareEvidencePort {
  final bundle.LlmPort _llm;
  final bundle.EvidencePort _fallback;

  /// Called with the reason whenever the fallback was used, so the host can
  /// log it.
  final void Function(Object reason)? onFallback;

  /// Output limit sent with every request.
  final int maxOutputTokens;

  /// Longest input, in characters, sent in one call; longer input is split.
  final int maxChunkChars;

  LlmEvidencePort({
    required bundle.LlmPort llm,
    bundle.EvidencePort? fallback,
    this.onFallback,
    this.maxOutputTokens = 8192,
    this.maxChunkChars = 3000,
  })  : assert(maxOutputTokens > 0),
        assert(maxChunkChars >= 8),
        _llm = llm,
        _fallback = fallback ?? EvidencePortAdapter();

  @override
  Future<List<bundle.EvidenceFragment>> extractFragments(
    String content,
    String mimeType,
  ) =>
      _extract(content, mimeType, const []);

  /// [extractFragments] with each unit's values: what the engine's reader
  /// finds in its words, and, for a dimension the reader found nothing for,
  /// one band label of that dimension the model chose (`chosenBy: model`).
  /// A label that is not one of the dimension's bands is dropped.
  @override
  Future<List<bundle.EvidenceFragment>> extractFragmentsOnScales(
    String content,
    String mimeType,
    List<Map<String, dynamic>> scales,
  ) =>
      _extract(content, mimeType, [for (final s in scales) Scale.fromJson(s)]);

  Future<List<bundle.EvidenceFragment>> _extract(
    String content,
    String mimeType,
    List<Scale> scales,
  ) async {
    if (content.trim().isEmpty) return const [];

    final out = <bundle.EvidenceFragment>[];
    try {
      for (final chunk in _chunks(content)) {
        final response = await _llm.complete(
          bundle.LlmRequest(
            systemPrompt: scales.isEmpty
                ? _systemPrompt
                : '$_systemPrompt\n${_scalePrompt(scales)}',
            prompt: 'Source type: $mimeType\n\n${chunk.text}',
            temperature: 0,
            maxTokens: maxOutputTokens,
            responseFormat: 'json',
          ),
        );
        final reason = response.finishReason;
        if (reason == 'length' || reason == 'max_tokens') {
          throw FormatException(
              'reply cut off at the output limit ($maxOutputTokens tokens)');
        }
        for (final item in _decodeUnits(response.content)) {
          final fragment = _toFragment(item, content, chunk.start);
          if (fragment == null) continue;
          out.add(scales.isEmpty
              ? fragment
              : ScaleReader.withValues(fragment, scales,
                  chosen: _chosenValues(item, scales)));
        }
      }
    } catch (e) {
      onFallback?.call(e);
      final fallback = _fallback;
      if (scales.isEmpty) return fallback.extractFragments(content, mimeType);
      final json = [for (final s in scales) s.toJson()];
      if (fallback is bundle.ScaleAwareEvidencePort) {
        return fallback.extractFragmentsOnScales(content, mimeType, json);
      }
      return [
        for (final f in await fallback.extractFragments(content, mimeType))
          ScaleReader.withValues(f, scales),
      ];
    }
    return out;
  }

  /// The scales told to the model: each dimension and its band labels, the
  /// only answers it may give.
  static String _scalePrompt(List<Scale> scales) {
    final lines = [
      for (final s in scales)
        '- ${s.dimension} (${s.unit}): '
            '${{for (final b in s.bands) b.label}.join(', ')}',
    ];
    return '''
values (object, optional): when a unit speaks of one of these dimensions, {dimension: label} with exactly one label listed for that dimension. Omit a dimension when no label fits or you are unsure; never invent a label.
${lines.join('\n')}''';
  }

  /// The band labels the model chose for [item], as values: only labels of
  /// the named dimension's bands; the band's range, with `chosenBy: model`.
  static Map<String, Map<String, dynamic>> _chosenValues(
      dynamic item, List<Scale> scales) {
    final raw = item is Map ? item['values'] : null;
    if (raw is! Map) return const {};
    final out = <String, Map<String, dynamic>>{};
    for (final e in raw.entries) {
      final label = e.value;
      if (label is! String) continue;
      for (final s in scales.where((s) => s.dimension == '${e.key}')) {
        final band = s.bands.where((b) => b.label == label).firstOrNull;
        if (band == null) continue;
        out['${e.key}'] = {
          'min': band.min,
          'max': band.max,
          'unit': s.unit,
          'scaleId': s.scaleId,
          'label': band.label,
          'chosenBy': 'model',
        };
        break;
      }
    }
    return out;
  }

  /// Cuts [content] into pieces of at most [maxChunkChars], preferring a
  /// blank line, then a line break, then a space.
  List<({int start, String text})> _chunks(String content) {
    final chunks = <({int start, String text})>[];
    var start = 0;
    while (start < content.length) {
      var end = start + maxChunkChars;
      if (end >= content.length) {
        end = content.length;
      } else {
        final floor = start + maxChunkChars ~/ 2;
        var cut = content.lastIndexOf('\n\n', end - 2);
        if (cut >= floor) {
          end = cut + 2;
        } else if ((cut = content.lastIndexOf('\n', end - 1)) >= floor) {
          end = cut + 1;
        } else if ((cut = content.lastIndexOf(' ', end - 1)) >= floor) {
          end = cut + 1;
        } else if (_isHighSurrogate(content.codeUnitAt(end - 1))) {
          end -= 1;
        }
      }
      if (end <= start) end = start + 1;
      chunks.add((start: start, text: content.substring(start, end)));
      start = end;
    }
    return chunks;
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

  @override
  Future<double> computeConfidence(String fragment) =>
      _fallback.computeConfidence(fragment);

  @override
  Future<String> classifyFragment(String fragment) =>
      _fallback.classifyFragment(fragment);

  /// Reads the reply as a JSON array, or an object holding one under
  /// `units`. Throws [FormatException] for anything else.
  List<dynamic> _decodeUnits(String reply) {
    var text = reply.trim();
    if (text.startsWith('```')) {
      final firstBreak = text.indexOf('\n');
      final lastFence = text.lastIndexOf('```');
      if (firstBreak < 0 || lastFence <= firstBreak) {
        throw const FormatException('unterminated code fence');
      }
      text = text.substring(firstBreak + 1, lastFence).trim();
    }
    final decoded = jsonDecode(text);
    if (decoded is List) return decoded;
    if (decoded is Map && decoded['units'] is List) {
      return decoded['units'] as List;
    }
    throw const FormatException('reply is not a list of units');
  }

  bundle.EvidenceFragment? _toFragment(
      dynamic item, String content, int chunkStart) {
    if (item is! Map) return null;
    final text = item['text'];
    final kind = item['kind'];
    final confidence = item['confidence'];
    if (text is! String || text.trim().isEmpty) return null;
    if (kind is! String || !bundle.statementKinds.contains(kind)) return null;
    if (confidence is! num) return null;

    // A verbatim claim is trusted only when the words are in the source;
    // the position is then taken from the source, not from the model.
    var verbatim = item['verbatim'] == true;
    int? offset;
    if (verbatim) {
      var at = content.indexOf(text, chunkStart);
      if (at < 0) at = content.indexOf(text);
      if (at < 0) {
        verbatim = false;
      } else {
        offset = at;
      }
    }

    final hints = item['entityHints'];
    return bundle.EvidenceFragment(
      text: text,
      type: kind,
      confidence: confidence.toDouble().clamp(0.0, 1.0),
      sourceOffset: offset,
      sourceLength: offset == null ? null : text.length,
      verbatim: verbatim,
      emphasis: item['emphasis'] == true,
      entityHints: hints is List
          ? hints.whereType<String>().where((h) => h.trim().isNotEmpty).toList()
          : const [],
    );
  }
}
