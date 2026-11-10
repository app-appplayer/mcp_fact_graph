/// Entity validators (integrity schema §2..§4, §7): the rules a record must
/// satisfy when it is created or changed.
///
/// Each validator is a pure function of the record (and, for an update, the
/// stored record it replaces); it returns the rules that fail and never throws.
/// Rules that need another record — a reference that must exist, a count over
/// stored data — are checked by `ValidatingStorages` and `IntegrityService`,
/// which can look things up.
library;

import 'package:mcp_bundle/mcp_bundle.dart' show Lexer, Parser;

import '../domain/entities/candidate.dart';
import '../domain/entities/claim.dart';
import '../domain/entities/context_bundle.dart';
import '../domain/entities/evaluation_run.dart';
import '../domain/entities/evidence.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/fragment.dart';
import '../domain/entities/pattern.dart';
import '../domain/entities/relation.dart';
import '../domain/entities/response_validation.dart';
import '../domain/entities/rubric.dart';
import '../domain/entities/skill.dart';
import '../domain/entities/summary_node.dart';
import '../domain/entities/view.dart';
import 'integrity_model.dart';

IntegrityViolation _v(String rule, String type, String id, String message,
        [IntegritySeverity severity = IntegritySeverity.error]) =>
    IntegrityViolation(
        rule: rule,
        entityType: type,
        entityId: id,
        message: message,
        severity: severity);

bool _inRange01(double v) => v >= 0.0 && v <= 1.0;

// ---- temporal (TM) --------------------------------------------------------------------

List<IntegrityViolation> _temporal(
  String type,
  String id, {
  required DateTime createdAt,
  DateTime? updatedAt,
  DateTime? existingCreatedAt,
  DateTime? existingUpdatedAt,
}) =>
    [
      if (existingCreatedAt != null && createdAt != existingCreatedAt)
        _v('TM-1', type, id, 'createdAt cannot change after creation'),
      if (updatedAt != null &&
          existingUpdatedAt != null &&
          updatedAt.isBefore(existingUpdatedAt))
        _v('TM-2', type, id, 'updatedAt moved backwards'),
    ];

// ---- L0 --------------------------------------------------------------------------------

/// EV-3 required fields, EV-4 `sourceRef` is a URI, TM-1.
List<IntegrityViolation> validateEvidence(Evidence e, [Evidence? existing]) => [
      for (final (name, value) in [
        ('evidenceId', e.evidenceId),
        ('workspaceId', e.workspaceId),
        ('contentHash', e.contentHash),
      ])
        if (value.isEmpty)
          _v('EV-3', 'evidence', e.evidenceId, '$name is required'),
      if (e.sourceRef != null && !_validUri(e.sourceRef!))
        _v('EV-4', 'evidence', e.evidenceId,
            'sourceRef "${e.sourceRef}" is not a valid URI'),
      ..._temporal('evidence', e.evidenceId,
          createdAt: e.createdAt, existingCreatedAt: existing?.createdAt),
    ];

bool _validUri(String s) {
  if (s.contains(RegExp(r'\s'))) return false;
  final u = Uri.tryParse(s);
  return u != null && (u.hasScheme || u.path.isNotEmpty);
}

final RegExp _camelCase =
    RegExp(r'^[\p{Ll}\p{Lo}][\p{L}\p{N}]*$', unicode: true);

/// FR-2 confidence range, FR-5 field keys in camelCase (letters of any script).
List<IntegrityViolation> validateFragment(Fragment f) => [
      if (!_inRange01(f.confidence))
        _v('FR-2', 'fragment', f.fragmentId,
            'confidence ${f.confidence} is outside 0..1'),
      for (final key in f.fields.keys)
        if (!_camelCase.hasMatch(key))
          _v('FR-5', 'fragment', f.fragmentId, 'field "$key" is not camelCase'),
    ];

// ---- L1 --------------------------------------------------------------------------------

const _needsResolved = {'ready', 'confirmed', 'promoted'};
const _terminalCandidate = {'rejected', 'promoted', 'orphaned', 'merged'};

/// CA-1 status and resolution agree; on update also CA-4 (the audit trail only
/// grows), CA-5 (a terminal candidate does not change status; `confirmed` may
/// only become `promoted`) and TM-1 / TM-2.
List<IntegrityViolation> validateCandidate(Candidate c, [Candidate? existing]) {
  final out = <IntegrityViolation>[];
  if (_needsResolved.contains(c.status.name) &&
      c.resolutionState != ResolutionState.resolved) {
    out.add(_v('CA-1', 'candidate', c.candidateId,
        '${c.status.name} candidate is ${c.resolutionState.name}, not resolved'));
  }
  if (existing != null) {
    final before = existing.status.name;
    if (c.status != existing.status) {
      if (_terminalCandidate.contains(before)) {
        out.add(_v('CA-5', 'candidate', c.candidateId,
            'a $before candidate cannot change status to ${c.status.name}'));
      } else if (before == 'confirmed' && c.status.name != 'promoted') {
        out.add(_v('CA-5', 'candidate', c.candidateId,
            'a confirmed candidate can only become promoted'));
      }
    }
    if (c.auditTrail.length < existing.auditTrail.length) {
      out.add(_v(
          'CA-4', 'candidate', c.candidateId, 'the audit trail cannot shrink'));
    } else {
      for (var i = 0; i < existing.auditTrail.length; i++) {
        final a = existing.auditTrail[i], b = c.auditTrail[i];
        if (a.action != b.action || a.timestamp != b.timestamp) {
          out.add(_v('CA-4', 'candidate', c.candidateId,
              'audit trail entry $i was rewritten'));
          break;
        }
      }
    }
  }
  out.addAll(_temporal('candidate', c.candidateId,
      createdAt: c.createdAt,
      updatedAt: c.updatedAt,
      existingCreatedAt: existing?.createdAt,
      existingUpdatedAt: existing?.updatedAt));
  return out;
}

/// FT-6 `occurredAt` not after `createdAt` (a warning: TM-5 says an appointment
/// may lie in the future), TM-1.
/// The payload fields a fact of a type must carry (FT-5, a warning: a fact
/// that came from a confirmed candidate already has them).
const _factPayloadMinimum = <String, List<String>>{
  'appointment': ['startAt'],
  'expense': ['date', 'amount'],
  'shipment': ['partner', 'sku', 'qty'],
  'action_item': ['description'],
  'actionItem': ['description'],
};

List<IntegrityViolation> validateFact(Fact f, [Fact? existing]) => [
      for (final k in _factPayloadMinimum[f.factType] ?? const <String>[])
        if (f.payload[k] == null)
          _v(
              'FT-5',
              'fact',
              f.factId,
              'a ${f.factType} fact needs the payload field "$k"',
              IntegritySeverity.warning),
      if (f.occurredAt.isAfter(f.createdAt))
        _v('FT-6', 'fact', f.factId, 'occurredAt is after createdAt',
            IntegritySeverity.warning),
      if (f.occurredAt.isAfter(DateTime.now().add(const Duration(minutes: 1))))
        _v('TM-5', 'fact', f.factId, 'occurredAt is in the future',
            IntegritySeverity.warning),
      ..._temporal('fact', f.factId,
          createdAt: f.createdAt, existingCreatedAt: existing?.createdAt),
    ];

/// RE-3 no self reference, RE-4 `validFrom` before `validTo`, RE-5 a confirmed
/// relation has support (`evidenceRefs`, or a person who confirmed it:
/// `attributes['confirmedBy']`), TM-1.
List<IntegrityViolation> validateRelation(Relation r, [Relation? existing]) => [
      if (r.fromEntityId == r.toEntityId)
        _v('RE-3', 'relation', r.relationId, 'relates an entity to itself'),
      if (r.validFrom != null &&
          r.validTo != null &&
          !r.validFrom!.isBefore(r.validTo!))
        _v('RE-4', 'relation', r.relationId, 'validFrom is not before validTo'),
      if (r.status == RelationStatus.confirmed &&
          r.evidenceRefs.isEmpty &&
          r.attributes['confirmedBy'] == null)
        _v('RE-5', 'relation', r.relationId,
            'a confirmed relation needs evidenceRefs or confirmedBy'),
      ..._temporal('relation', r.relationId,
          createdAt: r.createdAt, existingCreatedAt: existing?.createdAt),
    ];

/// TM-4 the period ends after it starts, TM-1.
List<IntegrityViolation> validateView(View v, [View? existing]) => [
      if (!v.period.end.isAfter(v.period.start))
        _v('TM-4', 'view', v.viewId, 'period end is not after its start'),
      ..._temporal('view', v.viewId,
          createdAt: v.createdAt, existingCreatedAt: existing?.createdAt),
    ];

// ---- L2 --------------------------------------------------------------------------------

/// SN-5 is the lifecycle's; TM-1 / TM-2.
List<IntegrityViolation> validateSummary(SummaryNode s,
        [SummaryNode? existing]) =>
    _temporal('summary', s.summaryId,
        createdAt: s.createdAt,
        updatedAt: s.updatedAt,
        existingCreatedAt: existing?.createdAt,
        existingUpdatedAt: existing?.updatedAt);

/// CB-1 only confirmed facts, CB-2 active summaries (warning), CB-3 the token
/// estimate within the budget, CB-4 the node count within the budget.
List<IntegrityViolation> validateContextBundle(InternalContextBundle b) => [
      for (final f in b.facts)
        if (f.status != FactStatus.confirmed)
          _v('CB-1', 'bundle', b.bundleId, 'fact ${f.factId} is not confirmed'),
      for (final s in b.summaries)
        if (s.status != SummaryStatus.active)
          _v(
              'CB-2',
              'bundle',
              b.bundleId,
              'summary ${s.summaryId} is ${s.status.name}',
              IntegritySeverity.warning),
      if (b.budget.maxTokens > 0 && b.tokenEstimate > b.budget.maxTokens)
        _v('CB-3', 'bundle', b.bundleId,
            'tokenEstimate ${b.tokenEstimate} exceeds ${b.budget.maxTokens}'),
      if (b.budget.maxNodes > 0 &&
          b.facts.length + b.summaries.length > b.budget.maxNodes)
        _v('CB-4', 'bundle', b.bundleId,
            '${b.facts.length + b.summaries.length} nodes exceed ${b.budget.maxNodes}'),
    ];

/// CL-V3 a conflicting claim says why (`metadata['conflictReason']` or
/// contradicting evidence), CL-V6 confidence range.
List<IntegrityViolation> validateClaim(VerifiableClaim c,
        [VerifiableClaim? existing]) =>
    [
      if ((c.verificationStatus == ClaimStatus.conflicting ||
              c.verificationStatus == ClaimStatus.disputed) &&
          c.metadata['conflictReason'] == null &&
          c.contradictingEvidenceIds.isEmpty &&
          c.metadata['disputedWith'] == null &&
          (c.metadata['validation'] as Map?)?['disputedWith'] == null)
        _v('CL-V3', 'claim', c.claimId,
            'a conflicting claim has no conflictReason'),
      if (!_inRange01(c.confidence))
        _v('CL-V6', 'claim', c.claimId,
            'confidence ${c.confidence} is outside 0..1'),
      ..._temporal('claim', c.claimId,
          createdAt: c.createdAt, existingCreatedAt: existing?.createdAt),
    ];

/// RV-1 every claim belongs to this validation, RV-2 a conflicting claim means
/// the result is not `passed`, RV-4 each issue names claims of this validation.
List<IntegrityViolation> validateResponseValidation(ResponseValidation v) {
  final ids = {for (final c in v.extractedClaims) c.claimId};
  return [
    for (final c in v.extractedClaims)
      if (c.responseId != null && c.responseId != v.validationId)
        _v('RV-1', 'validation', v.validationId,
            'claim ${c.claimId} belongs to ${c.responseId}'),
    if (v.result == ValidationResult.passed &&
        v.extractedClaims
            .any((c) => c.verificationStatus == ClaimStatus.conflicting))
      _v('RV-2', 'validation', v.validationId,
          'a conflicting claim but the result is passed'),
    for (final i in v.issues)
      for (final id in i.relatedClaimIds)
        if (!ids.contains(id))
          _v('RV-4', 'validation', v.validationId,
              'issue ${i.issueId} names claim $id, which is not in this validation'),
  ];
}

// ---- L3 --------------------------------------------------------------------------------

/// PT-3 confidence range, PT-4 the valid period is ordered, PT-5 a confirmed
/// pattern has at least 3 supporting facts, TM-1 / TM-2.
/// PT-6 the status changes the pattern lifecycle allows.
const _patternNext = <PatternStatus, Set<PatternStatus>>{
  PatternStatus.observed: {PatternStatus.proposed},
  PatternStatus.proposed: {
    PatternStatus.confirmed,
    PatternStatus.rejected,
    PatternStatus.merged,
  },
  PatternStatus.confirmed: {PatternStatus.codified, PatternStatus.deprecated},
  PatternStatus.codified: {PatternStatus.deprecated},
  PatternStatus.deprecated: {PatternStatus.archived},
  PatternStatus.rejected: {PatternStatus.archived},
};

List<IntegrityViolation> validatePattern(Pattern p, [Pattern? existing]) => [
      if (existing != null &&
          existing.status != p.status &&
          !(_patternNext[existing.status]?.contains(p.status) ?? false))
        _v('PT-6', 'pattern', p.patternId,
            'status cannot go from ${existing.status.name} to ${p.status.name}'),
      if (!_inRange01(p.confidence))
        _v('PT-3', 'pattern', p.patternId,
            'confidence ${p.confidence} is outside 0..1'),
      if (p.validFrom != null &&
          p.validTo != null &&
          !p.validFrom!.isBefore(p.validTo!))
        _v('PT-4', 'pattern', p.patternId, 'validFrom is not before validTo'),
      if (p.status == PatternStatus.confirmed && p.supportingFactIds.length < 3)
        _v('PT-5', 'pattern', p.patternId,
            'a confirmed pattern needs 3 supporting facts (has ${p.supportingFactIds.length})'),
      ..._temporal('pattern', p.patternId,
          createdAt: p.createdAt,
          updatedAt: p.updatedAt,
          existingCreatedAt: existing?.createdAt,
          existingUpdatedAt: existing?.updatedAt),
    ];

final RegExp _semver = RegExp(r'^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.\-+]+)?$');

bool _parses(String expression) {
  try {
    Parser(Lexer(expression).tokenize()).parse();
    return true;
  } catch (_) {
    return false;
  }
}

/// SK-1 steps are numbered 1, 2, 3 .. without gaps or repeats, SK-2 every gate
/// condition parses, SK-4 the version is semantic (X.Y.Z), SK-5 an active or
/// published skill has at least one step, TM-1 / TM-2.
List<IntegrityViolation> validateSkill(Skill s, [Skill? existing]) {
  final out = <IntegrityViolation>[];
  final orders = [for (final st in s.steps) st.order]..sort();
  for (var i = 0; i < orders.length; i++) {
    if (orders[i] != i + 1) {
      out.add(_v('SK-1', 'skill', s.skillId,
          'step orders must be 1..${orders.length} without gaps or repeats'));
      break;
    }
  }
  for (final g in s.qualityGates) {
    if (!_parses(g.condition)) {
      out.add(_v('SK-2', 'skill', s.skillId,
          'gate "${g.name}" has an invalid condition "${g.condition}"'));
    }
  }
  if (!_semver.hasMatch(s.version)) {
    out.add(
        _v('SK-4', 'skill', s.skillId, 'version "${s.version}" is not X.Y.Z'));
  }
  if ((s.status == SkillStatus.active || s.status == SkillStatus.published) &&
      s.steps.isEmpty) {
    out.add(_v('SK-5', 'skill', s.skillId,
        'an ${s.status.name} skill needs at least one step'));
  }
  out.addAll(_temporal('skill', s.skillId,
      createdAt: s.createdAt,
      updatedAt: s.updatedAt,
      existingCreatedAt: existing?.createdAt,
      existingUpdatedAt: existing?.updatedAt));
  return out;
}

/// RB-1 the weights add up to 1 (±0.001), RB-2 every dimension has a weight,
/// RB-3 thresholds are ordered (`fail` < `pass` < `excellent`), RB-4 the score
/// levels of a dimension do not overlap. Rules RB-1 / RB-2 apply once weights
/// are given: a rubric without weights scores its dimensions equally.
List<IntegrityViolation> validateRubric(Rubric r, [Rubric? existing]) {
  final out = <IntegrityViolation>[];
  if (r.weights.isNotEmpty) {
    final sum = r.weights.values.fold<double>(0, (a, b) => a + b);
    if ((sum - 1.0).abs() > 0.001) {
      out.add(
          _v('RB-1', 'rubric', r.rubricId, 'weights add up to $sum, not 1'));
    }
    for (final d in r.dimensions) {
      if (!r.weights.containsKey(d.dimensionId)) {
        out.add(_v('RB-2', 'rubric', r.rubricId,
            'dimension ${d.dimensionId} has no weight'));
      }
    }
  }
  num? t(String k) => r.thresholds[k] is num ? r.thresholds[k] as num : null;
  final fail = t('fail'), pass = t('pass'), excellent = t('excellent');
  if ((fail != null && pass != null && fail >= pass) ||
      (pass != null && excellent != null && pass >= excellent) ||
      (fail != null && excellent != null && fail >= excellent)) {
    out.add(_v('RB-3', 'rubric', r.rubricId,
        'thresholds must rise: fail < pass < excellent'));
  }
  for (final d in r.dimensions) {
    final levels = [...d.levels]
      ..sort((a, b) => a.minScore.compareTo(b.minScore));
    for (var i = 1; i < levels.length; i++) {
      if (levels[i].minScore <= levels[i - 1].maxScore) {
        out.add(_v('RB-4', 'rubric', r.rubricId,
            'levels of ${d.dimensionId} overlap: ${levels[i - 1].label} / ${levels[i].label}'));
        break;
      }
    }
  }
  out.addAll(_temporal('rubric', r.rubricId,
      createdAt: r.createdAt,
      updatedAt: r.updatedAt,
      existingCreatedAt: existing?.createdAt,
      existingUpdatedAt: existing?.updatedAt));
  return out;
}

/// ER-4 the dimension scores are the rubric's dimensions, ER-5 the total is the
/// weighted mean of the scores (the rubric is given for these two).
List<IntegrityViolation> validateEvaluationRun(EvaluationRun e,
    {Rubric? rubric}) {
  final out = <IntegrityViolation>[];
  if (rubric != null && e.status == EvaluationStatus.completed) {
    final dims = {for (final d in rubric.dimensions) d.dimensionId};
    final keys = e.output.dimensionScores.keys.toSet();
    if (keys.length != dims.length || !keys.containsAll(dims)) {
      out.add(_v('ER-4', 'evaluation', e.evaluationId,
          'dimension scores do not match the rubric dimensions'));
    }
    if (e.output.dimensionScores.isNotEmpty) {
      var weighted = 0.0, total = 0.0;
      for (final entry in e.output.dimensionScores.entries) {
        final w =
            rubric.weights.isEmpty ? 1.0 : (rubric.weights[entry.key] ?? 1.0);
        weighted += entry.value * w;
        total += w;
      }
      final expected = total > 0 ? weighted / total : 0.0;
      if ((e.output.totalScore - expected).abs() > 0.001) {
        out.add(_v('ER-5', 'evaluation', e.evaluationId,
            'total ${e.output.totalScore} is not the weighted mean $expected'));
      }
    }
  }
  return out;
}
