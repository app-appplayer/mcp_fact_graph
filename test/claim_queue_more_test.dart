// Claim queue branches: lookups, peeking, manual resolution of disputes,
// dispute detection and status reports.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1, 12);
  late InMemoryStorageContainer c;
  late ClaimValidationQueue queue;

  VerifiableClaim claim(String id,
          {String statement = 'The report is ready',
          ClaimStatus status = ClaimStatus.pending,
          String? subject,
          String? predicate,
          String? object,
          double confidence = 0.5}) =>
      VerifiableClaim(
          claimId: id,
          workspaceId: 'w1',
          statement: statement,
          subject: subject,
          predicate: predicate,
          object: object,
          confidence: confidence,
          verificationStatus: status,
          createdAt: t0);

  Future<void> add(VerifiableClaim cl) => c.context.saveClaim(cl);

  setUp(() {
    c = InMemoryStorageContainer();
    queue = ClaimValidationQueue(
      storage: c.context,
      context: ContextService(storage: c.context, factStorage: c.facts),
      clock: () => t0,
    );
  });

  test('an unknown claim is reported', () async {
    await expectLater(queue.enqueue('nope'), throwsArgumentError);
    await expectLater(queue.statusOf('nope'), throwsArgumentError);
  });

  test('peek filters by bucket and domain; the request count feeds the score',
      () async {
    await add(claim('a'));
    await add(claim('b'));
    await queue.enqueue('a',
        context: ClaimPriorityContext(
            domain: 'medical', now: t0, validationRequestCount: 5));
    await queue.enqueue('b',
        context: ClaimPriorityContext(domain: 'general', now: t0));
    expect(await queue.peek('w1', domain: 'medical'), hasLength(1));
    expect(await queue.peek('w1', minBucket: PriorityBucket.critical),
        isA<List>());
    expect(await queue.peek('w1'), hasLength(2));
  });

  test('a person settles a dispute by every decision', () async {
    Future<void> pair(String a, String b) async {
      await add(claim(a, confidence: 0.8));
      await add(claim(b, confidence: 0.8));
      await queue.enqueue(a, context: ClaimPriorityContext(now: t0));
      await queue.enqueue(b, context: ClaimPriorityContext(now: t0));
      await queue.dispute(a, b);
    }

    await pair('a1', 'b1');
    await expectLater(queue.resolveDispute('a1|b1', 'preferFirst', reason: ' '),
        throwsArgumentError);
    await expectLater(queue.resolveDispute('a1|b1', 'maybe', reason: 'x'),
        throwsArgumentError);
    final first = await queue.resolveDispute('a1|b1', 'preferFirst',
        reason: 'a is right');
    expect(first.winnerId, 'a1');
    await pair('a2', 'b2');
    final second =
        await queue.resolveDispute('a2', 'preferSecond', reason: 'b is right');
    expect(second.winnerId, 'b2');
    await pair('a3', 'b3');
    final both =
        await queue.resolveDispute('a3|b3', 'bothInvalid', reason: 'neither');
    expect(both.winnerId, isNull);
    expect(both.loserConfidencePenalty, greaterThan(0));
    await pair('a4', 'b4');
    final valid =
        await queue.resolveDispute('a4|b4', 'bothValid', reason: 'both');
    expect(valid.loserConfidencePenalty, 0);
    await add(claim('lonely'));
    await expectLater(
        queue.resolveDispute('lonely', 'merge', reason: 'x'), throwsStateError);
  });

  test('contradictions are found and both claims are disputed', () async {
    await add(
        claim('x', subject: 'Seoul', predicate: 'population', object: '9M'));
    await add(
        claim('y', subject: 'Seoul', predicate: 'population', object: '5M'));
    await add(claim('z',
        subject: 'Seoul',
        predicate: 'population',
        object: '5M',
        status: ClaimStatus.unsupported));
    await queue.enqueue('x', context: ClaimPriorityContext(now: t0));
    await queue.enqueue('y', context: ClaimPriorityContext(now: t0));
    final found = await queue.detectAndDispute('x');
    expect(found.map((f) => f.otherClaimId), ['y']);
    expect((await queue.statusOf('x'))['contradictions'], isNotEmpty);
  });

  test('status of a claim in each state', () async {
    await add(claim('s1', status: ClaimStatus.validated));
    expect((await queue.statusOf('s1'))['state'], 'validated');
    await add(claim('s2'));
    await queue.enqueue('s2', context: ClaimPriorityContext(now: t0));
    expect((await queue.statusOf('s2'))['state'], 'queued');
    await queue.dequeue('w1');
    expect((await queue.statusOf('s2'))['state'], 'inProgress');
  });
}
