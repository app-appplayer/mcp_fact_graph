// A claim anchored by its numbers is judged the same in every language: an
// accurate restatement is supported, a wrong number conflicts, an invented
// claim is unsupported.

import 'package:mcp_fact_graph/mcp_fact_graph.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 6, 1);
  late InMemoryStorageContainer c;

  Future<void> record(String id, String summary) => c.facts.saveFact(Fact(
        factId: id,
        workspaceId: 'w1',
        factType: 'note',
        summary: summary,
        status: FactStatus.confirmed,
        occurredAt: t0,
        candidateId: 'c',
        createdAt: t0,
      ));

  Future<ClaimStatus> judge(String text, {ResponsePolicy? policy}) async {
    final gate = ResponseValidationService(
        facts: c.facts,
        context: c.context,
        policy: policy ?? const ResponsePolicy.multilingual(),
        clock: () => DateTime.utc(2026, 7));
    final v = await gate.validate(workspaceId: 'w1', responseText: text);
    return v.extractedClaims.single.verificationStatus;
  }

  setUp(() async {
    c = InMemoryStorageContainer();
    await record('ko', '이가 법무 검토 결과를 11월 8일까지 공유하기로 함. 파일럿 일정은 12월 12일로 확정.');
    await record('en',
        'Legal review results are due on November 8 from Lee. Pilot is set for December 12.');
    await record('ja', '法務レビューの結果は11月8日までに共有する。パイロットは12月12日に確定。');
    await record('zh', '法务审核结果须在11月8日前共享。试点日程已确定为12月12日。');
  });

  test('a reworded Korean answer is supported', () async {
    expect(await judge('법무 검토 결과는 이 담당자가 11월 8일까지 공유하기로 되어 있습니다.'),
        ClaimStatus.supported);
    expect(await judge('파일럿 일정은 12월 12일로 확정되어 있습니다.'), ClaimStatus.supported);
  });

  test('the same restatement is supported in English, Japanese and Chinese',
      () async {
    expect(await judge('The pilot has been confirmed for December 12 already.'),
        ClaimStatus.supported);
    expect(await judge('パイロットの日程は12月12日に確定されています。'), ClaimStatus.supported);
    expect(await judge('试点日程已经确定为12月12日了。'), ClaimStatus.supported);
  });

  test('a wrong number conflicts in every language', () async {
    expect(await judge('파일럿 일정은 12월 20일로 확정되어 있습니다.'), ClaimStatus.conflicting);
    expect(await judge('Pilot is set for December 20, as planned.'),
        ClaimStatus.conflicting);
    expect(await judge('パイロットは12月20日に確定します。'), ClaimStatus.conflicting);
    expect(await judge('试点日程已经确定为12月20日了。'), ClaimStatus.conflicting);
  });

  test('numbers alone do not support a claim about something else', () async {
    expect(await judge('예산 회의는 12월 12일에 진행될 예정입니다.'),
        isNot(ClaimStatus.supported));
    expect(await judge('The weather forecast says 12 degrees on 8 days.'),
        isNot(ClaimStatus.supported));
  });

  test('a claim without numbers keeps the plain share rule', () async {
    expect(await judge('법무 검토 결과를 공유하기로 되어 있습니다 정말로 그렇습니다.'),
        ClaimStatus.speculation);
  });

  test('the anchored share is a policy value', () async {
    const strict = ResponsePolicy.multilingual(minAnchoredOverlap: 0.9);
    expect(
        await judge('법무 검토 결과는 이 담당자가 11월 8일까지 공유하기로 되어 있습니다.', policy: strict),
        ClaimStatus.speculation);
  });

  test('an introduction ending with a colon and a question are not claims',
      () async {
    final gate = ResponseValidationService(
        facts: c.facts, context: c.context, clock: () => DateTime.utc(2026, 7));
    for (final text in [
      'Based on the information I have, one pilot is set:',
      '이 정보를 바탕으로 확인된 일정은 다음과 같습니다：',
      'Which pilot dates are confirmed for the team?',
      '확정된 파일럿 일정이 언제인지 알려 드릴까요？',
    ]) {
      final v = await gate.validate(workspaceId: 'w1', responseText: text);
      expect(v.extractedClaims, isEmpty, reason: text);
      expect(v.sanitizedResponse, text);
    }
    final v = await gate.validate(
        workspaceId: 'w1',
        responseText:
            'One pilot is set:\nPilot is set for December 12.\nIt is lovely weather today.');
    expect(v.extractedClaims.length, 2);
    expect(v.sanitizedResponse, contains('weather today [unverified].'));
  });

  test('the runtime hands the host policy to the gate', () async {
    final rt = FactGraphRuntime.inMemory(
      defaultWorkspaceId: 'w1',
      responsePolicy:
          const ResponsePolicy(opinionMarkers: ['for what it is worth']),
    );
    expect(rt.responseValidationService!.policy.opinionMarkers,
        ['for what it is worth']);
    final v = await rt.responseValidationService!.validate(
        workspaceId: 'w1',
        responseText: 'For what it is worth, nothing else is known here.');
    expect(v.extractedClaims.single.claimType, ClaimType.opinion);
    final hosted = FactGraphRuntime.fromStorages(InMemoryStorageContainer(),
        responsePolicy: const ResponsePolicy(minAnchoredOverlap: 0.9));
    expect(hosted.responseValidationService!.policy.minAnchoredOverlap, 0.9);
  });
}
