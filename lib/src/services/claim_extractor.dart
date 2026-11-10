/// Claim extraction (spec 04 §18.1): split a text into claims, classify each,
/// and optionally link them to the fact graph.
///
/// Three modes. `rule` uses the sentence splitter and the patterns below;
/// `llm` asks the host's model ([LlmClaimExtractor]); `hybrid` runs the rules
/// and, when a model is given, adds what it finds that the rules did not,
/// merging claims with the same normalised text. Without a model `hybrid` is
/// `rule`, and `llm` is refused.
library;

import '../domain/entities/claim.dart';
import '../domain/entities/entity.dart';
import '../domain/entities/fact.dart';
import 'response_validation_service.dart' show ClaimSpan, extractClaimSpans;
import 'text_terms.dart';

enum ClaimExtractionMode { rule, llm, hybrid }

/// A claim found by a model: its text and type, and where it is in the text.
class ExtractedClaimSpan {
  const ExtractedClaimSpan(this.text, this.start, this.end,
      {this.claimType, this.confidence = 0.8});
  final String text;
  final int start, end;
  final ClaimType? claimType;
  final double confidence;
}

typedef LlmClaimExtractor = Future<List<ExtractedClaimSpan>> Function(
    String text, List<String> claimTypes);

class EntityMention {
  const EntityMention(this.text, this.type, {this.linkedEntityId});
  final String text, type;
  final String? linkedEntityId;

  Map<String, dynamic> toJson() => {
        'text': text,
        'type': type,
        if (linkedEntityId != null) 'linkedEntityId': linkedEntityId,
      };
}

class ExtractedClaim {
  ExtractedClaim({
    required this.claimId,
    required this.text,
    required this.normalizedText,
    required this.claimType,
    required this.confidence,
    required this.start,
    required this.end,
    required this.source,
    this.entities = const [],
    this.supporting = const [],
    this.contradicting = const [],
  });

  final String claimId, text, normalizedText;
  final ClaimType claimType;
  final double confidence;
  final int start, end;

  /// `rule` or `llm`.
  final String source;
  final List<EntityMention> entities;
  final List<String> supporting, contradicting;

  Map<String, dynamic> toJson({bool graph = false}) => {
        'claimId': claimId,
        'text': text,
        'normalizedText': normalizedText,
        'claimType': claimType.name,
        'confidence': confidence,
        'spans': [
          {'start': start, 'end': end},
        ],
        'entities': [for (final e in entities) e.toJson()],
        'source': source,
        if (graph)
          'graphLinks': {
            'supporting': supporting,
            'contradicting': contradicting,
            'linkedEntities': [
              for (final e in entities)
                if (e.linkedEntityId != null) e.linkedEntityId,
            ],
          },
      };
}

class ClaimExtractionResult {
  const ClaimExtractionResult(this.claims, this.statistics, this.metadata);
  final List<ExtractedClaim> claims;
  final Map<String, dynamic> statistics, metadata;
}

class TextClaimExtractor {
  TextClaimExtractor({this.llm, String Function(String prefix)? newId})
      : _newId = newId ?? _defaultId;

  final LlmClaimExtractor? llm;
  final String Function(String) _newId;
  static int _n = 0;
  static String _defaultId(String p) =>
      '${p}_${DateTime.now().microsecondsSinceEpoch}_${_n++}';

  static final _number = RegExp(
      r'\d[\d,.]*\s*(%|원|달러|usd|krw|won|dollars?|명|개|건|kg|km)?',
      caseSensitive: false);
  static final _dateWord = RegExp(
      r'\b(\d{4}-\d{1,2}-\d{1,2}|\d{1,2}/\d{1,2}|yesterday|today|tomorrow|january|february|march|april|may|june|july|august|september|october|november|december|monday|tuesday|wednesday|thursday|friday|saturday|sunday|last (week|month|year)|next (week|month|year))\b|\d{4}년|\d{1,2}월|\d{1,2}일|어제|오늘|내일|지난|다음',
      caseSensitive: false);
  static final _causal = RegExp(
      r'\b(because|caused|causes|due to|resulted in|led to|therefore|so that)\b|때문|원인|으로 인해|그래서',
      caseSensitive: false);
  static final _comparative = RegExp(
      r'\b(more|less|better|worse|faster|slower|higher|lower|larger|smaller|than)\b|보다|더 (빠|느|높|낮|크|작)',
      caseSensitive: false);
  static final _opinion = RegExp(
      r'\b(i think|i believe|in my opinion|seems|should|elegant|beautiful|ugly|nice|great|bad|good)\b|생각|같다|좋|나쁘|아름',
      caseSensitive: false);
  static final _prediction = RegExp(
      r'\b(will|going to|expected to|forecast)\b|할 것|예정|전망',
      caseSensitive: false);
  static final _hypothetical =
      RegExp(r'\b(if|would|could|might|suppose)\b|만약|라면', caseSensitive: false);

  /// The type a sentence is, by its markers; the first that applies.
  static ClaimType classify(String s) {
    if (_hypothetical.hasMatch(s)) return ClaimType.hypothetical;
    if (_causal.hasMatch(s)) return ClaimType.causal;
    if (_comparative.hasMatch(s)) return ClaimType.comparative;
    if (_opinion.hasMatch(s)) return ClaimType.opinion;
    if (_prediction.hasMatch(s)) return ClaimType.prediction;
    if (_number.hasMatch(s) && RegExp(r'\d').hasMatch(s)) {
      return _dateWord.hasMatch(s) && !RegExp(r'%|원|달러|usd|krw').hasMatch(s)
          ? ClaimType.temporal
          : ClaimType.quantitative;
    }
    if (_dateWord.hasMatch(s)) return ClaimType.temporal;
    return ClaimType.fact;
  }

  static String normalize(String s) =>
      s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  /// Extract the claims of [text]. [claimTypes] limits the result to those
  /// types; [entities] and [facts] (the workspace's, as of the caller's
  /// `asOf`) are used when [linkToGraph] is on.
  Future<ClaimExtractionResult> extract(
    String text, {
    ClaimExtractionMode mode = ClaimExtractionMode.hybrid,
    List<String> claimTypes = const [],
    bool linkToGraph = false,
    List<Entity> entities = const [],
    List<Fact> facts = const [],
    DateTime? asOf,
  }) async {
    if (mode == ClaimExtractionMode.llm && llm == null) {
      throw StateError('llm extraction needs a model, and none is configured');
    }
    final found = <ExtractedClaim>[];
    final seen = <String>{};
    void add(
        String t, int s, int e, ClaimType? type, double conf, String source) {
      final norm = normalize(t);
      if (norm.isEmpty || !seen.add(norm)) return;
      final ty = type ?? classify(t);
      if (claimTypes.isNotEmpty && !claimTypes.contains(ty.name)) return;
      found.add(ExtractedClaim(
        claimId: _newId('clm'),
        text: t.trim(),
        normalizedText: norm,
        claimType: ty,
        confidence: conf,
        start: s,
        end: e,
        source: source,
      ));
    }

    var usedLlm = false;
    if (mode != ClaimExtractionMode.llm) {
      for (final ClaimSpan sp in extractClaimSpans(text)) {
        add(sp.text, sp.start, sp.end, null, 0.7, 'rule');
      }
    }
    if (llm != null && mode != ClaimExtractionMode.rule) {
      usedLlm = true;
      for (final c in await llm!(text, claimTypes)) {
        add(c.text, c.start, c.end, c.claimType, c.confidence, 'llm');
      }
    }
    found.sort((a, b) => a.start.compareTo(b.start));

    final out = <ExtractedClaim>[];
    for (final c in found) {
      var mentions = const <EntityMention>[];
      var supporting = const <String>[];
      var contradicting = const <String>[];
      if (linkToGraph) {
        final lower = c.text.toLowerCase();
        mentions = [
          for (final e in entities)
            if (lower.contains(e.canonicalName.toLowerCase()) ||
                e.aliases.any(
                    (a) => a.isNotEmpty && lower.contains(a.toLowerCase())))
              EntityMention(e.canonicalName, e.type,
                  linkedEntityId: e.entityId),
        ];
        final terms = TextTerms.of(c.text);
        final nums = RegExp(r'\d+(?:\.\d+)?')
            .allMatches(c.text)
            .map((m) => m.group(0)!)
            .toSet();
        final s = <String>[], x = <String>[];
        for (final f in facts) {
          if (asOf != null && f.occurredAt.isAfter(asOf)) continue;
          final text =
              [f.summary, ...f.payload.values.map((v) => '$v')].join(' ');
          if (TextTerms.overlap(terms, TextTerms.of(text)) < 0.5) continue;
          final fn = RegExp(r'\d+(?:\.\d+)?')
              .allMatches(text)
              .map((m) => m.group(0)!)
              .toSet();
          (nums.isNotEmpty && fn.isNotEmpty && !nums.every(fn.contains) ? x : s)
              .add(f.factId);
        }
        supporting = s;
        contradicting = x;
      }
      out.add(ExtractedClaim(
        claimId: c.claimId,
        text: c.text,
        normalizedText: c.normalizedText,
        claimType: c.claimType,
        confidence: c.confidence,
        start: c.start,
        end: c.end,
        source: c.source,
        entities: mentions,
        supporting: supporting,
        contradicting: contradicting,
      ));
    }
    final byType = <String, int>{};
    for (final c in out) {
      byType[c.claimType.name] = (byType[c.claimType.name] ?? 0) + 1;
    }
    return ClaimExtractionResult(
      out,
      {
        'totalClaims': out.length,
        'byType': byType,
        'bySource': {
          'rule': out.where((c) => c.source == 'rule').length,
          'llm': out.where((c) => c.source == 'llm').length,
        },
        if (linkToGraph)
          'linkedClaims': out
              .where((c) => c.entities.isNotEmpty || c.supporting.isNotEmpty)
              .length,
      },
      {
        'mode': mode.name,
        'llmUsed': usedLlm,
        if (asOf != null) 'asOf': asOf.toUtc().toIso8601String(),
      },
    );
  }
}
