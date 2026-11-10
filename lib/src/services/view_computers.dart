/// View computers - the deterministic calculation behind each view type.
///
/// A view states exact figures and states (FR-VIEW-001); nothing here calls an
/// LLM. A host adds or replaces a computer by view type when it builds
/// `FactGraphService(viewComputers: ...)`.
library;

import '../domain/entities/fact.dart';

/// Computes the metrics of a view from the facts of its period.
typedef ViewComputer = Map<String, dynamic> Function(
  List<Fact> facts,
  String? scope,
);

/// The computer every service has: `basic`, used for any view type without
/// its own computer. The package computes no domain view by itself; a host
/// registers its own (`FactGraphService(viewComputers: ...)`), and
/// [starterViewComputers] is a set for a personal ledger and schedule it can
/// opt into.
final Map<String, ViewComputer> basicViewComputers = {
  'basic': computeBasicView,
};

/// Computers for the view types of a personal ledger and schedule:
/// `expense` (totals) and `schedule` (appointments in order). Pass them to
/// `FactGraphService(viewComputers: starterViewComputers)` to use them.
final Map<String, ViewComputer> starterViewComputers = {
  'expense': computeExpenseView,
  'schedule': computeScheduleView,
};

/// The old default set (`expense`, `schedule`, `basic`). It is no longer the
/// default: pass [starterViewComputers] to keep the earlier behaviour.
@Deprecated('Use starterViewComputers and pass it explicitly')
final Map<String, ViewComputer> defaultViewComputers = {
  ...starterViewComputers,
  ...basicViewComputers,
};

/// Counts and kinds of the facts.
Map<String, dynamic> computeBasicView(List<Fact> facts, String? scope) => {
      'factCount': facts.length,
      'factTypes': facts.map((f) => f.factType).toSet().toList(),
    };

/// Totals of the `expense` facts: overall, per category and per day.
///
/// An amount is the fact payload's numeric `amount`; a fact without a numeric
/// amount is counted in `count` and listed in `unpriced`, not added to a total.
Map<String, dynamic> computeExpenseView(List<Fact> facts, String? scope) {
  final expenses = facts.where((f) => f.factType == 'expense').toList();
  var total = 0.0;
  final byCategory = <String, double>{};
  final byDay = <String, double>{};
  final unpriced = <String>[];
  for (final fact in expenses) {
    final amount = fact.payload['amount'];
    if (amount is! num) {
      unpriced.add(fact.factId);
      continue;
    }
    total += amount;
    final category = (fact.payload['category'] ?? 'uncategorized').toString();
    byCategory[category] = (byCategory[category] ?? 0) + amount;
    final day = _dayOf(fact.payload['date']) ?? _isoDay(fact.occurredAt);
    byDay[day] = (byDay[day] ?? 0) + amount;
  }
  return {
    'count': expenses.length,
    'total': total,
    'byCategory': byCategory,
    'byDay': Map.fromEntries(
      byDay.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    ),
    'unpriced': unpriced,
  };
}

/// The `appointment` facts in start order.
///
/// The start is the payload's `startAt` (ISO 8601 text or a DateTime); a fact
/// without a readable start goes last in the order the facts were given.
Map<String, dynamic> computeScheduleView(List<Fact> facts, String? scope) {
  final appointments = facts.where((f) => f.factType == 'appointment').toList();
  DateTime? startOf(Fact f) {
    final v = f.payload['startAt'];
    if (v is DateTime) return v;
    if (v is String) return DateTime.tryParse(v);
    return null;
  }

  final dated = <(DateTime, Fact)>[];
  final undated = <Fact>[];
  for (final f in appointments) {
    final start = startOf(f);
    if (start == null) {
      undated.add(f);
    } else {
      dated.add((start, f));
    }
  }
  dated.sort((a, b) => a.$1.compareTo(b.$1));
  Map<String, dynamic> item(Fact f, DateTime? start) => {
        'factId': f.factId,
        'startAt': start?.toIso8601String(),
        'title': f.payload['title'] ?? f.summary,
        if (f.payload['location'] != null) 'location': f.payload['location'],
      };
  return {
    'count': appointments.length,
    'items': [
      for (final d in dated) item(d.$2, d.$1),
      for (final f in undated) item(f, null),
    ],
  };
}

String? _dayOf(Object? value) {
  if (value is DateTime) return _isoDay(value);
  if (value is String) {
    final parsed = DateTime.tryParse(value);
    if (parsed != null) return _isoDay(parsed);
  }
  return null;
}

String _isoDay(DateTime t) =>
    '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
