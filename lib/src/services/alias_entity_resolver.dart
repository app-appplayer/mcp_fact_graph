/// AliasEntityResolver - find the entity a name refers to (spec 12 §9).
///
/// A name is matched against the canonical names and registered aliases of the
/// workspace's entities in layers, strongest first:
///
/// 1. exact (canonical name 1.0, alias 0.95);
/// 2. normalized (case, accents, punctuation, titles and company suffixes
///    removed: canonical 0.90, alias 0.85);
/// 3. fuzzy (Jaro-Winkler at or above 0.80, ×0.80);
/// 4. phonetic (Soundex, person names only, 0.65);
/// 5. semantic (a host-supplied similarity, ×0.75), when given.
///
/// The confidence of a match is then raised by context (same workspace, the
/// expected type, recently used entities, entities that co-occur through
/// relations) and lowered for archived or rarely used entities. A match at or
/// above [AliasResolverConfig.autoLinkConfidence] is linked without asking;
/// lower ones are returned as alternatives for a person or the host to decide.
///
/// [AliasLearning] adds aliases to entities when a match is confirmed, without
/// ever giving one entity another's name.
library;

import '../domain/entities/entity.dart';
import '../ports/llm_port.dart';
import '../ports/storage_port.dart';

// ---- normalization -------------------------------------------------------------------

const _accents = {
  'à': 'a', 'á': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a', 'ā': 'a',
  'ç': 'c', 'ć': 'c', 'č': 'c', //
  'è': 'e', 'é': 'e', 'ê': 'e', 'ë': 'e', 'ē': 'e', 'ę': 'e', 'ě': 'e',
  'ì': 'i', 'í': 'i', 'î': 'i', 'ï': 'i', 'ī': 'i', //
  'ñ': 'n', 'ń': 'n', 'ň': 'n', //
  'ò': 'o', 'ó': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o', 'ø': 'o', 'ō': 'o',
  'ù': 'u', 'ú': 'u', 'û': 'u', 'ü': 'u', 'ū': 'u', 'ů': 'u', //
  'ý': 'y', 'ÿ': 'y', 'š': 's', 'ś': 's', 'ž': 'z', 'ź': 'z', 'ż': 'z',
  'ł': 'l', 'ß': 'ss', 'đ': 'd', 'ď': 'd', 'ř': 'r', 'ť': 't',
};

String _removeAccents(String s) {
  final b = StringBuffer();
  for (final r in s.runes) {
    final ch = String.fromCharCode(r);
    b.write(_accents[ch] ?? ch);
  }
  return b.toString();
}

/// Normal form of a person's or general name: lower case, accents removed,
/// titles (Mr, Mrs, Ms, Dr, Prof) and generation suffixes (Jr, Sr, II, III, IV)
/// dropped, punctuation removed, whitespace collapsed. Letters and digits of
/// every script are kept.
String normalizeAliasName(String name) {
  var s = _removeAccents(name.toLowerCase().trim());
  s = s.replaceFirst(RegExp(r'^(mr|mrs|ms|dr|prof)\.?\s+'), '');
  s = s.replaceFirst(RegExp(r'\s+(jr|sr|iii?|iv)\.?$'), '');
  s = s.replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), '');
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// Normal form of an organization name: lower case, accents removed, a leading
/// "the" or "a" and trailing Inc, Corp, LLC, Ltd, Co, Company dropped,
/// punctuation removed except `&`.
String normalizeOrgAliasName(String name) {
  var s = _removeAccents(name.toLowerCase().trim());
  s = s.replaceFirst(RegExp(r'^(the|a)\s+'), '');
  s = s.replaceFirst(RegExp(r'\s*\b(inc|corp|llc|ltd|co|company)\.?$'), '');
  s = s.replaceAll(RegExp(r'[^\p{L}\p{N}\s&]', unicode: true), '');
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

bool _isOrg(String? type) =>
    type == 'organization' || type == 'org' || type == 'company';

String _normalizeFor(String? type, String name) =>
    _isOrg(type) ? normalizeOrgAliasName(name) : normalizeAliasName(name);

/// Spellings a name is commonly written as, normalized and distinct: for a
/// person the first name, last name, first initial with last name, and
/// "last, first"; for an organization its acronym.
List<String> generateAliasVariants(String canonicalName, String type) {
  final variants = <String>[canonicalName];
  final parts = canonicalName.trim().split(RegExp(r'\s+'));
  if (type == 'person' && parts.length >= 2) {
    variants
      ..add(parts.first)
      ..add(parts.last)
      ..add('${parts.first[0]}. ${parts.last}')
      ..add('${parts.last}, ${parts.first}');
  } else if (_isOrg(type) && parts.length >= 2) {
    variants.add(parts.map((w) => w[0]).join());
  }
  return variants.map((v) => _normalizeFor(type, v)).toSet().toList();
}

// ---- string similarity -----------------------------------------------------------------

/// Jaro-Winkler similarity, 0..1.
double jaroWinkler(String a, String b) {
  if (a == b) return 1.0;
  if (a.isEmpty || b.isEmpty) return 0.0;
  final window = (a.length > b.length ? a.length : b.length) ~/ 2 - 1;
  final aMatched = List.filled(a.length, false);
  final bMatched = List.filled(b.length, false);
  var matches = 0;
  for (var i = 0; i < a.length; i++) {
    final lo = i - window < 0 ? 0 : i - window;
    final hi = i + window + 1 > b.length ? b.length : i + window + 1;
    for (var j = lo; j < hi; j++) {
      if (bMatched[j] || a[i] != b[j]) continue;
      aMatched[i] = bMatched[j] = true;
      matches++;
      break;
    }
  }
  if (matches == 0) return 0.0;
  var transpositions = 0, k = 0;
  for (var i = 0; i < a.length; i++) {
    if (!aMatched[i]) continue;
    while (!bMatched[k]) {
      k++;
    }
    if (a[i] != b[k]) transpositions++;
    k++;
  }
  final m = matches.toDouble();
  final jaro = (m / a.length + m / b.length + (m - transpositions / 2) / m) / 3;
  var prefix = 0;
  for (var i = 0; i < a.length && i < b.length && i < 4; i++) {
    if (a[i] != b[i]) break;
    prefix++;
  }
  return jaro + prefix * 0.1 * (1 - jaro);
}

/// Soundex code of a Latin-script word, or empty when it has no Latin letter.
String soundex(String word) {
  const codes = {
    'b': '1', 'f': '1', 'p': '1', 'v': '1', //
    'c': '2', 'g': '2', 'j': '2', 'k': '2', 'q': '2', 's': '2', 'x': '2',
    'z': '2', //
    'd': '3', 't': '3', 'l': '4', 'm': '5', 'n': '5', 'r': '6',
  };
  final letters = _removeAccents(word.toLowerCase())
      .split('')
      .where((c) => RegExp(r'[a-z]').hasMatch(c))
      .toList();
  if (letters.isEmpty) return '';
  final out = StringBuffer(letters.first.toUpperCase());
  var last = codes[letters.first] ?? '';
  for (final c in letters.skip(1)) {
    final code = codes[c] ?? '';
    if (code.isNotEmpty && code != last) out.write(code);
    if (c != 'h' && c != 'w') last = code;
    if (out.length == 4) break;
  }
  return out.toString().padRight(4, '0');
}

/// Soundex of each word, joined; equal for names that sound alike.
String phoneticCode(String name) => normalizeAliasName(name)
    .split(' ')
    .where((w) => w.isNotEmpty)
    .map(soundex)
    .join(' ');

// ---- matches -----------------------------------------------------------------------------

enum AliasMatchType {
  exactCanonical,
  exactAlias,
  normalizedCanonical,
  normalizedAlias,
  fuzzy,
  phonetic,
  semantic,
}

/// Where a name was seen, which makes some candidates likelier.
class AliasMatchContext {
  const AliasMatchContext({
    this.workspaceId,
    this.expectedType,
    this.recentEntityIds = const [],
    this.coOccurringEntityIds = const [],
  });

  final String? workspaceId;
  final String? expectedType;
  final List<String> recentEntityIds;

  /// Entities already resolved in the same text.
  final List<String> coOccurringEntityIds;
}

class AliasMatch {
  const AliasMatch({
    required this.entity,
    required this.matchType,
    required this.confidence,
    required this.matchedValue,
  });

  final Entity entity;
  final AliasMatchType matchType;
  final double confidence;
  final String matchedValue;

  bool get isHighConfidence => confidence >= 0.85;
  bool get needsConfirmation => confidence >= 0.5 && confidence < 0.85;
  bool get isLowConfidence => confidence < 0.5;
}

class AliasResolverConfig {
  const AliasResolverConfig({
    this.minConfidence = 0.5,
    this.autoLinkConfidence = 0.90,
    this.fuzzyMinScore = 0.80,
    this.phoneticTypes = const {'person'},
    this.useFuzzy = true,
    this.usePhonetic = true,
  });

  final double minConfidence;
  final double autoLinkConfidence;
  final double fuzzyMinScore;

  /// Entity types phonetic matching applies to.
  final Set<String> phoneticTypes;
  final bool useFuzzy, usePhonetic;
}

/// Similarity of two names by meaning, 0..1; supplied by the host (embeddings).
typedef SemanticNameSimilarity = Future<double> Function(String a, String b);

/// The normal form of a name for comparison, by entity type; the host's
/// language and domain decide what to drop (titles, legal suffixes).
typedef NameNormalizer = String Function(String? type, String name);

class AliasEntityResolver implements EntityResolutionPort {
  AliasEntityResolver({
    required EntityStoragePort entities,
    RelationStoragePort? relations,
    this.config = const AliasResolverConfig(),
    this.semantic,
    this.nameNormalizer,
  })  : _entities = entities,
        _relations = relations;

  final EntityStoragePort _entities;
  final RelationStoragePort? _relations;
  final AliasResolverConfig config;
  final SemanticNameSimilarity? semantic;

  /// The host's normal form of a name. Without one the English rules ship
  /// with the package apply ([normalizeAliasName], [normalizeOrgAliasName]:
  /// lower case, accents, English titles and legal suffixes dropped).
  final NameNormalizer? nameNormalizer;

  String _norm(String? type, String name) =>
      (nameNormalizer ?? _normalizeFor)(type, name);

  /// Entities that [query] may refer to, best first, at or above
  /// [minConfidence] (default: the configuration's).
  Future<List<AliasMatch>> resolveMatches(
    String query, {
    AliasMatchContext context = const AliasMatchContext(),
    int maxResults = 10,
    double? minConfidence,
  }) async {
    final floor = minConfidence ?? config.minConfidence;
    final all = await _entities.queryEntities(EntityQuery(
        workspaceId: context.workspaceId, entityType: context.expectedType));
    final out = <AliasMatch>[];
    for (final e in all) {
      if (e.status == EntityStatus.merged || e.status == EntityStatus.deleted) {
        continue;
      }
      final found = await _best(e, query);
      if (found == null) continue;
      final conf = await _confidence(found.$1, found.$2, e, context);
      if (conf >= floor) {
        out.add(AliasMatch(
            entity: e,
            matchType: found.$1,
            confidence: conf,
            matchedValue: found.$3));
      }
    }
    out.sort((a, b) => b.confidence.compareTo(a.confidence));
    return out.take(maxResults).toList();
  }

  /// The strongest layer at which [e] matches [query]: type, raw score, value.
  Future<(AliasMatchType, double, String)?> _best(
      Entity e, String query) async {
    if (e.canonicalName == query) {
      return (AliasMatchType.exactCanonical, 1.0, query);
    }
    if (e.aliases.contains(query))
      return (AliasMatchType.exactAlias, 1.0, query);
    final q = _norm(e.type, query);
    if (q.isEmpty) return null;
    if (_norm(e.type, e.canonicalName) == q) {
      return (AliasMatchType.normalizedCanonical, 1.0, e.canonicalName);
    }
    for (final a in e.aliases) {
      if (_norm(e.type, a) == q) {
        return (AliasMatchType.normalizedAlias, 1.0, a);
      }
    }
    final names = [e.canonicalName, ...e.aliases];
    if (config.useFuzzy) {
      var best = 0.0;
      String? via;
      for (final n in names) {
        final s = jaroWinkler(q, _norm(e.type, n));
        if (s > best) {
          best = s;
          via = n;
        }
      }
      if (best >= config.fuzzyMinScore)
        return (AliasMatchType.fuzzy, best, via!);
    }
    if (config.usePhonetic && config.phoneticTypes.contains(e.type)) {
      final code = phoneticCode(query);
      if (code.isNotEmpty) {
        for (final n in names) {
          if (phoneticCode(n) == code) return (AliasMatchType.phonetic, 1.0, n);
        }
      }
    }
    final sem = semantic;
    if (sem != null) {
      var best = 0.0;
      String? via;
      for (final n in names) {
        final s = await sem(query, n);
        if (s > best) {
          best = s;
          via = n;
        }
      }
      if (best >= 0.5) return (AliasMatchType.semantic, best, via!);
    }
    return null;
  }

  Future<double> _confidence(
      AliasMatchType type, double raw, Entity e, AliasMatchContext c) async {
    final base = switch (type) {
      AliasMatchType.exactCanonical => 1.0,
      AliasMatchType.exactAlias => 0.95,
      AliasMatchType.normalizedCanonical => 0.90,
      AliasMatchType.normalizedAlias => 0.85,
      AliasMatchType.fuzzy => raw * 0.80,
      AliasMatchType.phonetic => 0.65,
      AliasMatchType.semantic => raw * 0.75,
    };
    var boost = 0.0;
    if (c.workspaceId != null && c.workspaceId == e.workspaceId) boost += 0.05;
    if (c.recentEntityIds.contains(e.entityId)) boost += 0.03;
    if (c.expectedType != null && c.expectedType == e.type) boost += 0.05;
    if (c.coOccurringEntityIds.isNotEmpty) {
      boost += await _coOccurrence(e, c.coOccurringEntityIds) * 0.10;
    }
    var penalty = 0.0;
    if (e.status == EntityStatus.archived) penalty += 0.15;
    if (((e.metadata['usageCount'] as num?) ?? 0) < 3) penalty += 0.05;
    return (base + boost - penalty).clamp(0.0, 1.0);
  }

  /// The share of [others] that [e] has a relation with.
  Future<double> _coOccurrence(Entity e, List<String> others) async {
    final rels = await _relations?.getRelationsForEntity(e.entityId);
    if (rels == null || rels.isEmpty) return 0.0;
    final linked = <String>{
      for (final r in rels)
        r.fromEntityId == e.entityId ? r.toEntityId : r.fromEntityId,
    };
    return others.where(linked.contains).length / others.length;
  }

  // ---- EntityResolutionPort -------------------------------------------------------------

  /// Link to the entity when the best match reaches the auto-link confidence;
  /// otherwise say a new one is needed and return the likely entities as
  /// alternatives.
  @override
  Future<EntityResolutionResult> resolve(EntityResolutionInput input) async {
    final matches = await resolveMatches(
      input.name,
      context: AliasMatchContext(
          workspaceId: input.workspaceId, expectedType: input.typeHint),
    );
    if (matches.isEmpty) {
      return const EntityResolutionResult(shouldCreate: true, confidence: 1.0);
    }
    final top = matches.first;
    if (top.confidence >= config.autoLinkConfidence) {
      return EntityResolutionResult(
        entityId: top.entity.entityId,
        shouldCreate: false,
        confidence: top.confidence,
        alternatives: [for (final m in matches.skip(1)) _toPort(m)],
      );
    }
    return EntityResolutionResult(
      shouldCreate: true,
      confidence: top.confidence,
      alternatives: [for (final m in matches) _toPort(m)],
    );
  }

  @override
  Future<List<EntityMatch>> findMatches(String query, String entityType) async {
    final matches = await resolveMatches(query,
        context: AliasMatchContext(
            expectedType: entityType.isEmpty ? null : entityType));
    return [for (final m in matches) _toPort(m)];
  }

  EntityMatch _toPort(AliasMatch m) => EntityMatch(
        entityId: m.entity.entityId,
        name: m.entity.canonicalName,
        entityType: m.entity.type,
        confidence: m.confidence,
        reason: m.matchType.name,
      );
}

// ---- alias learning -------------------------------------------------------------------------

enum AliasSource { userConfirmed, llmExtracted, coOccurrence, systemInferred }

/// What to do when a proposed alias already names another entity.
enum AliasConflictPolicy {
  /// Do not add it; report the conflict.
  reject,

  /// Do not add it; report the conflict for a person to settle.
  prompt,

  /// Add it here and remove it from the other entities.
  override,
}

class AliasLearnResult {
  const AliasLearnResult({
    required this.added,
    this.pending = false,
    this.conflictingEntityIds = const [],
    this.alreadyKnown = false,
  });

  final bool added;

  /// Seen but waiting for more confirmations.
  final bool pending;
  final List<String> conflictingEntityIds;
  final bool alreadyKnown;
}

class AliasLearning {
  AliasLearning({
    required EntityStoragePort entities,
    this.minConfirmations = 2,
    this.conflictPolicy = AliasConflictPolicy.prompt,
    this.nameNormalizer,
    DateTime Function()? clock,
  })  : _entities = entities,
        _clock = clock ?? DateTime.now;

  /// The host's normal form of a name, as for [AliasEntityResolver]; the
  /// package's English rules apply without one.
  final NameNormalizer? nameNormalizer;

  String _norm(String? type, String name) =>
      (nameNormalizer ?? _normalizeFor)(type, name);

  final EntityStoragePort _entities;
  final DateTime Function() _clock;

  /// Times a system-found alias must be seen before it is added; a person's
  /// confirmation (and an extraction by a model, which is its own evidence)
  /// adds it at once.
  final int minConfirmations;
  final AliasConflictPolicy conflictPolicy;

  static double confidenceOf(AliasSource s) => switch (s) {
        AliasSource.userConfirmed => 1.0,
        AliasSource.llmExtracted => 0.8,
        AliasSource.coOccurrence => 0.6,
        AliasSource.systemInferred => 0.5,
      };

  /// Learn [alias] for [entityId] from a confirmed or observed match. Nothing
  /// is added when the entity already has it (by normalized form), or another
  /// entity of the workspace has it (see [conflictPolicy]). The alias's source
  /// and confidence are kept in `attributes['aliasInfo']`.
  Future<AliasLearnResult> learn(
      String entityId, String alias, AliasSource source) async {
    final entity = await _entities.getEntity(entityId);
    if (entity == null) throw ArgumentError('Entity not found: $entityId');
    final norm = _norm(entity.type, alias);
    if (norm.isEmpty) return const AliasLearnResult(added: false);
    if (_norm(entity.type, entity.canonicalName) == norm ||
        entity.aliases.any((a) => _norm(entity.type, a) == norm)) {
      return const AliasLearnResult(added: false, alreadyKnown: true);
    }
    final conflicts = <Entity>[
      for (final other in await _entities
          .queryEntities(EntityQuery(workspaceId: entity.workspaceId)))
        if (other.entityId != entityId &&
            other.status != EntityStatus.merged &&
            other.status != EntityStatus.deleted &&
            (_norm(other.type, other.canonicalName) == norm ||
                other.aliases.any((a) => _norm(other.type, a) == norm)))
          other,
    ];
    if (conflicts.isNotEmpty) {
      if (conflictPolicy != AliasConflictPolicy.override) {
        return AliasLearnResult(
            added: false,
            conflictingEntityIds: [for (final c in conflicts) c.entityId]);
      }
      for (final c in conflicts) {
        await _entities.saveEntity(c.copyWith(
          aliases: [
            for (final a in c.aliases)
              if (_normalizeFor(c.type, a) != norm) a,
          ],
          updatedAt: _clock(),
        ));
      }
    }
    final attrs = Map<String, dynamic>.from(entity.attributes);
    if (source == AliasSource.coOccurrence ||
        source == AliasSource.systemInferred) {
      final pendingMap =
          Map<String, dynamic>.from((attrs['aliasCandidates'] as Map?) ?? {});
      final count = ((pendingMap[norm] as num?)?.toInt() ?? 0) + 1;
      if (count < minConfirmations) {
        pendingMap[norm] = count;
        attrs['aliasCandidates'] = pendingMap;
        await _entities.saveEntity(
            entity.copyWith(attributes: attrs, updatedAt: _clock()));
        return const AliasLearnResult(added: false, pending: true);
      }
      pendingMap.remove(norm);
      attrs['aliasCandidates'] = pendingMap;
    }
    final info = Map<String, dynamic>.from((attrs['aliasInfo'] as Map?) ?? {});
    info[alias] = {'source': source.name, 'confidence': confidenceOf(source)};
    attrs['aliasInfo'] = info;
    await _entities.saveEntity(entity.copyWith(
      aliases: [...entity.aliases, alias],
      attributes: attrs,
      updatedAt: _clock(),
    ));
    return AliasLearnResult(
        added: true,
        conflictingEntityIds: [for (final c in conflicts) c.entityId]);
  }
}
