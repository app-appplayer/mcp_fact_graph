// Classification (FR-CLASS-001): proposed, confirmed, reclassified with a
// history, the integrity rules CL-1..CL-5, unclassified targets.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryStorageContainer c;
  late ClassificationService service;
  var tick = 0;

  FactPolicy policy(String version) => FactPolicy(
        policyId: 'cls-policy',
        version: version,
        type: PolicyType.classification,
        scope: 'global',
        effectiveFrom: DateTime(2026),
        createdAt: DateTime(2026),
      );

  Future<String> fact([String id = 'f1']) async {
    await c.facts.saveFact(Fact(
      factId: id,
      workspaceId: 'w1',
      factType: 'expense',
      summary: 'lunch',
      occurredAt: DateTime(2026),
      candidateId: 'c',
      createdAt: DateTime(2026),
    ));
    return id;
  }

  setUp(() async {
    c = InMemoryStorageContainer();
    tick = 0;
    service = ClassificationService(
      storage: c.classifications,
      candidates: c.candidates,
      facts: c.facts,
      policies: c.policies,
      taxonomies: [
        const Taxonomy(
          taxonomyId: 'expense_category',
          categories: {'food', 'transportation', 'medical'},
        ),
        const Taxonomy(taxonomyId: 'priority', categories: {'high', 'low'}),
      ],
      clock: () => DateTime(2026, 6, 1).add(Duration(minutes: tick++)),
    );
    await c.policies.savePolicy(policy('1.0.0'));
  });

  Future<Classification> propose(String id, {String category = 'food'}) =>
      service.propose(
        targetType: 'fact',
        targetId: id,
        taxonomyId: 'expense_category',
        categoryId: category,
        policyVersion: '1.0.0',
        confidence: 0.8,
        rationale: 'a meal',
        evidenceRefs: const ['e1'],
      );

  group('life of a classification', () {
    test('proposed, then confirmed', () async {
      final id = await fact();
      final p = await propose(id);
      expect(p.status, ClassificationStatus.proposed);
      expect(p.policyVersion, '1.0.0');
      expect(p.evidenceRefs, ['e1']);
      final done = await service.confirm(p.classificationId);
      expect(done.status, ClassificationStatus.confirmed);
      expect(done.updatedAt, isNotNull);
      // confirming again changes nothing
      final again = await service.confirm(p.classificationId);
      expect(again.updatedAt, done.updatedAt);
    });

    test('a changed mind is a new classification that points at the old one',
        () async {
      final id = await fact();
      final first = await propose(id);
      await service.confirm(first.classificationId);
      final second = await service.reclassify(
        first.classificationId,
        categoryId: 'medical',
        policyVersion: '1.0.0',
        confirmed: true,
        rationale: 'it was a pharmacy',
      );
      expect(second.previousClassificationId, first.classificationId);
      expect(second.status, ClassificationStatus.confirmed);
      expect(second.categoryId, 'medical');
      final old =
          (await c.classifications.getClassification(first.classificationId))!;
      expect(old.status, ClassificationStatus.reclassified);
      // history keeps both, oldest first
      final history = await service.history('fact', id, 'expense_category');
      expect(history.map((h) => h.categoryId), ['food', 'medical']);
      // the standing one is the new one
      expect(
          (await service.current('fact', id, 'expense_category'))!.categoryId,
          'medical');
      // the replaced one cannot be reclassified or confirmed again
      await expectLater(
          service.reclassify(first.classificationId,
              categoryId: 'food', policyVersion: '1.0.0'),
          throwsStateError);
      await expectLater(
          service.confirm(first.classificationId), throwsStateError);
    });

    test('current prefers a confirmed classification to a later proposal',
        () async {
      final id = await fact();
      final a = await propose(id, category: 'food');
      await service.confirm(a.classificationId);
      await propose(id, category: 'transportation');
      expect(
          (await service.current('fact', id, 'expense_category'))!.categoryId,
          'food');
    });

    test(
        'a target with no classification is unclassified; taxonomies are separate',
        () async {
      final id = await fact();
      expect(await service.current('fact', id, 'expense_category'), isNull);
      await service.propose(
          targetType: 'fact',
          targetId: id,
          taxonomyId: 'priority',
          categoryId: 'high',
          policyVersion: '1.0.0');
      expect(await service.current('fact', id, 'expense_category'), isNull);
      expect(
          (await service.current('fact', id, 'priority'))!.categoryId, 'high');
    });

    test('a candidate can be classified too', () async {
      final cand = await FactGraphService(
        candidateStorage: c.candidates,
        entityStorage: c.entities,
        factStorage: c.facts,
        viewStorage: c.views,
      ).createCandidate(
          workspaceId: 'w1', objectType: 'note', fragments: const []);
      final p = await service.propose(
          targetType: 'candidate',
          targetId: cand.candidateId,
          taxonomyId: 'priority',
          categoryId: 'low',
          policyVersion: '1.0.0');
      expect(p.targetType, 'candidate');
    });
  });

  group('integrity rules', () {
    Future<ClassificationError> refused(Future<Object?> call) async {
      try {
        await call;
      } on ClassificationError catch (e) {
        return e;
      }
      fail('expected a ClassificationError');
    }

    test('CL-1: the target must exist and be a candidate or fact', () async {
      expect(
          (await refused(service.propose(
                  targetType: 'fact',
                  targetId: 'nope',
                  taxonomyId: 'priority',
                  categoryId: 'high',
                  policyVersion: '1.0.0')))
              .rule,
          'CL-1');
      expect(
          (await refused(service.propose(
                  targetType: 'view',
                  targetId: 'x',
                  taxonomyId: 'priority',
                  categoryId: 'high',
                  policyVersion: '1.0.0')))
              .rule,
          'CL-1');
    });

    test('CL-2: the taxonomy must be registered', () async {
      final id = await fact();
      expect(
          (await refused(service.propose(
                  targetType: 'fact',
                  targetId: id,
                  taxonomyId: 'unknown',
                  categoryId: 'x',
                  policyVersion: '1.0.0')))
              .rule,
          'CL-2');
      service.registerTaxonomy(
          const Taxonomy(taxonomyId: 'unknown', categories: {'x'}));
      expect(
          (await service.propose(
                  targetType: 'fact',
                  targetId: id,
                  taxonomyId: 'unknown',
                  categoryId: 'x',
                  policyVersion: '1.0.0'))
              .categoryId,
          'x');
    });

    test('CL-3: the category must be in the taxonomy', () async {
      final id = await fact();
      expect((await refused(propose(id, category: 'weather'))).rule, 'CL-3');
    });

    test('CL-4: confidence is between 0 and 1', () async {
      final id = await fact();
      for (final bad in [-0.1, 1.1]) {
        expect(
            (await refused(service.propose(
                    targetType: 'fact',
                    targetId: id,
                    taxonomyId: 'priority',
                    categoryId: 'high',
                    policyVersion: '1.0.0',
                    confidence: bad)))
                .rule,
            'CL-4');
      }
    });

    test('CL-5: the policy version must belong to a policy', () async {
      final id = await fact();
      expect(
          (await refused(service.propose(
                  targetType: 'fact',
                  targetId: id,
                  taxonomyId: 'priority',
                  categoryId: 'high',
                  policyVersion: '9.9.9')))
              .rule,
          'CL-5');
    });

    test('reclassify applies the same rules, and a refusal changes nothing',
        () async {
      final id = await fact();
      final first = await propose(id);
      expect(
          (await refused(service.reclassify(first.classificationId,
                  categoryId: 'weather', policyVersion: '1.0.0')))
              .rule,
          'CL-3');
      expect(
          (await c.classifications.getClassification(first.classificationId))!
              .status,
          ClassificationStatus.proposed);
    });
  });
}
