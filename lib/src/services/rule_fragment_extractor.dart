/// Fragment extraction without a model (SRS FR-3): rules and patterns over the
/// text of an evidence. Dates and times (ISO 8601 and common written forms,
/// English and Korean), amounts with a currency, quantities with a unit, and a
/// vendor after `at` / `from` or the Korean locative particle.
///
/// Each fragment is one sentence or line that had something in it; its
/// `confidence` follows how the field was found (an ISO date or a currency
/// amount 0.9, a written date 0.7, a bare number 0.5) and the fragment's is the
/// mean. Results of a rule are `confirmed`; a model's are `proposed` (the host's
/// extractor marks them so).
///
/// The rules are a pack for English and Korean text (ISO, written and Korean
/// dates; 24-hour, am/pm and Korean times; currency amounts in won, dollars,
/// euro, yen and pounds; quantities; vendors). The runtime uses this pack when
/// the host passes no `fragmentExtractor`; a host whose language or domain the
/// pack does not cover supplies its own `FragmentExtractorPort`.
library;

import '../domain/entities/evidence.dart';
import '../domain/entities/fragment.dart';
import '../ports/clock_id_ports.dart';
import 'ingestion_source.dart';

class RuleFragmentExtractor implements FragmentExtractorPort {
  RuleFragmentExtractor(
      {ClockPort clock = const WallClock(), IdPort ids = const ProcessIdPort()})
      : _clock = clock,
        _ids = ids;

  final ClockPort _clock;
  final IdPort _ids;

  @override
  List<ExtractionMethod> get supportedMethods => const [ExtractorType.rule];

  static const _months = {
    'jan': 1,
    'january': 1,
    'feb': 2,
    'february': 2,
    'mar': 3,
    'march': 3,
    'apr': 4,
    'april': 4,
    'may': 5,
    'jun': 6,
    'june': 6,
    'jul': 7,
    'july': 7,
    'aug': 8,
    'august': 8,
    'sep': 9,
    'sept': 9,
    'september': 9,
    'oct': 10,
    'october': 10,
    'nov': 11,
    'november': 11,
    'dec': 12,
    'december': 12,
  };

  static final _iso = RegExp(r'\b(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})\b');
  static final _koDate =
      RegExp(r'(?:(\d{4})\s*년\s*)?(\d{1,2})\s*월\s*(\d{1,2})\s*일');
  static final _enDate = RegExp(
      r'\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?:,?\s*(\d{4}))?\b',
      caseSensitive: false);
  static final _time24 = RegExp(r'\b([01]?\d|2[0-3]):([0-5]\d)\b');
  static final _time12 =
      RegExp(r'\b(\d{1,2})(?::([0-5]\d))?\s*(am|pm)\b', caseSensitive: false);
  static final _koTime =
      RegExp(r'(오전|오후)\s*(\d{1,2})\s*시(?:\s*(\d{1,2})\s*분)?');
  static final _currencyBefore = RegExp(
      r'(₩|\$|€|¥|£|KRW|USD|EUR|JPY|GBP)\s*([\d][\d,]*(?:\.\d+)?)',
      caseSensitive: false);
  static final _currencyAfter = RegExp(
      r'([\d][\d,]*(?:\.\d+)?)\s*(원|달러|엔|유로|won|krw|usd|eur|jpy|dollars?)(?![A-Za-z])',
      caseSensitive: false);
  static final _quantity = RegExp(
      r'\b(\d+)\s*(pcs?|pieces?|ea|boxes|box|units?|kg|g|l|ml|개|박스|병|권|kg)\b',
      caseSensitive: false);
  static final _qtyLabel =
      RegExp(r'\b(?:qty|quantity|수량)\s*[:=]?\s*(\d+)', caseSensitive: false);
  static final _vendor = RegExp(
      r'(?:\bat\b|\bfrom\b|\bto\b)\s+([A-Z][\w&.\-]*(?:\s+[A-Z][\w&.\-]*)*)|([\p{L}\d]+)\s*에서',
      unicode: true);

  static const _symbols = {
    '₩': 'KRW',
    r'$': 'USD',
    '€': 'EUR',
    '¥': 'JPY',
    '£': 'GBP'
  };
  static const _words = {
    '원': 'KRW',
    'won': 'KRW',
    'krw': 'KRW',
    '달러': 'USD',
    'dollar': 'USD',
    'dollars': 'USD',
    'usd': 'USD',
    '엔': 'JPY',
    'jpy': 'JPY',
    '유로': 'EUR',
    'eur': 'EUR',
  };

  String _date(int y, int m, int d) =>
      '${y.toString().padLeft(4, '0')}-${m.toString().padLeft(2, '0')}-${d.toString().padLeft(2, '0')}';

  @override
  Future<List<Fragment>> extract(
      Evidence evidence, ExtractionConfig config) async {
    final out = <Fragment>[];
    final year = evidence.createdAt.year;
    for (final segment
        in evidence.content.split(RegExp(r'(?<=[.!?。])\s+|\n+'))) {
      final text = segment.trim();
      if (text.isEmpty) continue;
      final fields = <String, dynamic>{};
      final conf = <String, double>{};

      var m = _iso.firstMatch(text);
      if (m != null) {
        fields['date'] = _date(int.parse(m.group(1)!), int.parse(m.group(2)!),
            int.parse(m.group(3)!));
        conf['date'] = 0.9;
      } else if ((m = _koDate.firstMatch(text)) != null) {
        fields['date'] = _date(
            m!.group(1) == null ? year : int.parse(m.group(1)!),
            int.parse(m.group(2)!),
            int.parse(m.group(3)!));
        conf['date'] = 0.7;
      } else if ((m = _enDate.firstMatch(text)) != null) {
        fields['date'] = _date(
            m!.group(3) == null ? year : int.parse(m.group(3)!),
            _months[m.group(1)!.toLowerCase()]!,
            int.parse(m.group(2)!));
        conf['date'] = 0.7;
      }

      String? time;
      if ((m = _koTime.firstMatch(text)) != null) {
        var h = int.parse(m!.group(2)!);
        if (m.group(1) == '오후' && h < 12) h += 12;
        if (m.group(1) == '오전' && h == 12) h = 0;
        time =
            '${h.toString().padLeft(2, '0')}:${(m.group(3) ?? '0').padLeft(2, '0')}';
      } else if ((m = _time12.firstMatch(text)) != null) {
        var h = int.parse(m!.group(1)!);
        final pm = m.group(3)!.toLowerCase() == 'pm';
        if (pm && h < 12) h += 12;
        if (!pm && h == 12) h = 0;
        time = '${h.toString().padLeft(2, '0')}:${(m.group(2) ?? '00')}';
      } else if ((m = _time24.firstMatch(text)) != null) {
        time = '${m!.group(1)!.padLeft(2, '0')}:${m.group(2)}';
      }
      if (time != null) {
        fields['time'] = time;
        conf['time'] = 0.8;
        if (fields['date'] != null) {
          fields['startAt'] = '${fields['date']}T$time:00';
          conf['startAt'] =
              [conf['date']!, 0.8].reduce((a, b) => a < b ? a : b);
        }
      }

      // The amount: a currency mark makes it certain.
      var amountSpan = <int>{};
      if ((m = _currencyBefore.firstMatch(text)) != null) {
        fields['amount'] = num.parse(m!.group(2)!.replaceAll(',', ''));
        final key = m.group(1)!;
        fields['currency'] = _symbols[key] ?? key.toUpperCase();
        conf['amount'] = 0.9;
        amountSpan = {m.start, m.end};
      } else if ((m = _currencyAfter.firstMatch(text)) != null) {
        fields['amount'] = num.parse(m!.group(1)!.replaceAll(',', ''));
        fields['currency'] =
            _words[m.group(2)!.toLowerCase()] ?? m.group(2)!.toUpperCase();
        conf['amount'] = 0.9;
        amountSpan = {m.start, m.end};
      }

      if ((m = _qtyLabel.firstMatch(text)) != null) {
        fields['qty'] = int.parse(m!.group(1)!);
        conf['qty'] = 0.9;
      } else if ((m = _quantity.firstMatch(text)) != null &&
          !(amountSpan.isNotEmpty &&
              m!.start >= amountSpan.first &&
              m.start < amountSpan.last)) {
        fields['qty'] = int.parse(m!.group(1)!);
        fields['unit'] = m.group(2)!.toLowerCase();
        conf['qty'] = 0.7;
      }

      if ((m = _vendor.firstMatch(text)) != null) {
        final v = (m!.group(1) ?? m.group(2))?.trim();
        if (v != null &&
            v.isNotEmpty &&
            !_months.containsKey(v.toLowerCase())) {
          fields['merchant'] = v;
          conf['merchant'] = 0.5;
        }
      }

      if (fields.isEmpty) continue;
      // Only the fields themselves count; unit and currency follow their value.
      final scored = conf.values.toList();
      final confidence = scored.reduce((a, b) => a + b) / scored.length;
      out.add(Fragment(
        fragmentId: _ids.generate('frag'),
        workspaceId: evidence.workspaceId,
        evidenceId: evidence.evidenceId,
        fields: {...fields, 'sourceText': text},
        confidence: double.parse(confidence.toStringAsFixed(3)),
        extractor: ExtractorType.rule,
        status: FragmentStatus.confirmed,
        createdAt: _clock.now(),
        metadata: {'fieldConfidence': conf, 'source': 'rule'},
      ));
    }
    return out;
  }
}
