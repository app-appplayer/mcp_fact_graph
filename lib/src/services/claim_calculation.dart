/// Calculations an answer states, checked as arithmetic (DDD 21 §2 item 6),
/// and the rewrite requests a host loops on (item 7).
library;

import '../domain/entities/claim.dart';
import '../domain/entities/response_validation.dart';
import 'text_terms.dart';

/// How the answer worked out a figure: the [value] it states, the
/// arithmetic [formula] (`+ - * /`, parentheses, numbers written as in the
/// facts) and the facts the operands come from.
class ClaimCalculation {
  const ClaimCalculation({
    required this.value,
    required this.formula,
    this.factIds = const [],
  });

  final num value;
  final String formula;
  final List<String> factIds;

  factory ClaimCalculation.fromJson(Map<String, dynamic> json) =>
      ClaimCalculation(
        value: json['value'] as num,
        formula: json['formula'] as String,
        factIds: [for (final id in json['factIds'] as List? ?? const []) '$id'],
      );

  Map<String, dynamic> toJson() =>
      {'value': value, 'formula': formula, 'factIds': factIds};

  /// [value] in the one spelling numbers are compared in.
  String get valueKey => TextTerms.normalizeNumber(formatNumber(value));
}

/// [n] as written: an integral value without a fraction.
String formatNumber(num n) =>
    n == n.roundToDouble() && n.abs() < 1e15 ? n.round().toString() : '$n';

/// The outcome of checking one [ClaimCalculation].
class CalculationCheck {
  const CalculationCheck(this.calculation,
      {required this.verified, this.result, this.reason});

  final ClaimCalculation calculation;
  final bool verified;

  /// The evaluated result, when the formula parsed.
  final num? result;

  /// Why the calculation failed.
  final String? reason;
}

/// Evaluates and checks calculations against the values of the facts they
/// cite.
abstract final class CalculationChecker {
  /// [calculation] checked: it parses, every operand is in [allowed] (the
  /// cited facts' values and the policy's constants, in one spelling), and
  /// the result equals the stated value at the precision it is written in.
  static CalculationCheck check(
      ClaimCalculation calculation, Set<String> allowed) {
    final List<String> operands;
    final num result;
    try {
      final e = _Parser(calculation.formula);
      result = e.parse();
      operands = e.operands;
    } on FormatException catch (x) {
      return CalculationCheck(calculation,
          verified: false,
          reason: 'cannot read "${calculation.formula}": '
              '${x.message}');
    }
    final missing = [
      for (final o in operands)
        if (!allowed.contains(o)) o,
    ];
    if (missing.isNotEmpty) {
      return CalculationCheck(calculation,
          verified: false,
          result: result,
          reason: '${missing.join(', ')} in "${calculation.formula}" is in '
              'none of the cited facts');
    }
    final written = formatNumber(calculation.value);
    final dot = written.indexOf('.');
    final decimals = dot < 0 ? 0 : written.length - dot - 1;
    final rounded = num.parse(result.toStringAsFixed(decimals));
    if (rounded != calculation.value) {
      return CalculationCheck(calculation,
          verified: false,
          result: result,
          reason: '${calculation.formula} = ${formatNumber(rounded)}, '
              'not $written');
    }
    return CalculationCheck(calculation, verified: true, result: result);
  }
}

/// A recursive-descent reader of `+ - * /` and parentheses over numbers.
class _Parser {
  _Parser(String text) : _tokens = _tokenize(text);

  final List<String> _tokens;
  var _i = 0;
  final operands = <String>[];

  static final _token = RegExp(r'\d+(?:[.,]\d+)*|[-+*/()]|\S');

  static List<String> _tokenize(String text) =>
      [for (final m in _token.allMatches(text)) m.group(0)!];

  num parse() {
    if (_tokens.isEmpty) throw const FormatException('empty formula');
    final v = _sum();
    if (_i < _tokens.length) {
      throw FormatException('unexpected "${_tokens[_i]}"');
    }
    return v;
  }

  String? get _peek => _i < _tokens.length ? _tokens[_i] : null;

  num _sum() {
    var v = _product();
    while (_peek == '+' || _peek == '-') {
      final op = _tokens[_i++];
      final r = _product();
      v = op == '+' ? v + r : v - r;
    }
    return v;
  }

  num _product() {
    var v = _unary();
    while (_peek == '*' || _peek == '/') {
      final op = _tokens[_i++];
      final r = _unary();
      if (op == '/' && r == 0) throw const FormatException('division by 0');
      v = op == '*' ? v * r : v / r;
    }
    return v;
  }

  num _unary() {
    if (_peek == '-') {
      _i++;
      return -_unary();
    }
    return _atom();
  }

  num _atom() {
    final t = _peek;
    if (t == null) throw const FormatException('unexpected end');
    _i++;
    if (t == '(') {
      final v = _sum();
      if (_peek != ')') throw const FormatException('missing ")"');
      _i++;
      return v;
    }
    if (!RegExp(r'^\d').hasMatch(t)) {
      throw FormatException('unexpected "$t"');
    }
    final key = TextTerms.normalizeNumber(t);
    operands.add(key);
    return num.parse(key);
  }
}

/// What a host gives its model to restate one sentence from.
class RewriteRequest {
  const RewriteRequest({
    required this.claimId,
    required this.statement,
    required this.status,
    this.reason,
    this.factIds = const [],
  });

  final String claimId;
  final String statement;
  final ClaimStatus status;
  final String? reason;

  /// The facts to restate it from: the contradicting facts of a conflict,
  /// the nearest facts otherwise.
  final List<String> factIds;

  Map<String, dynamic> toJson() => {
        'claimId': claimId,
        'statement': statement,
        'status': status.name,
        if (reason != null) 'reason': reason,
        'factIds': factIds,
      };
}

/// The sentences of [validation] the gate could not stand behind, each with
/// the facts to restate it from. Opinions are not listed.
List<RewriteRequest> rewriteRequestsOf(ResponseValidation validation) => [
      for (final c in validation.extractedClaims)
        if (c.claimType != ClaimType.opinion &&
            c.verificationStatus != ClaimStatus.supported)
          RewriteRequest(
            claimId: c.claimId,
            statement: c.statement,
            status: c.verificationStatus,
            reason: c.metadata['unsupportedReason'] as String?,
            factIds: c.verificationStatus == ClaimStatus.conflicting
                ? c.contradictingEvidenceIds
                : [
                    for (final id
                        in c.metadata['nearestFactIds'] as List? ?? const [])
                      '$id',
                  ],
          ),
    ];
