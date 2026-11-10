/// TextTerms - the single text analysis used for retrieval and context
/// selection.
///
/// Letter/digit words are lower-cased whole terms. A run of Han, Hiragana,
/// Katakana or Hangul characters yields overlapping character bigrams (a
/// one-character run is its own term), so a query matches facts written in the
/// same language without a word segmenter. Everything else separates terms.
library;

import '../domain/entities/fact.dart';

/// The text of a fact that search and context selection read: its summary and
/// the values of its payload.
String factSearchText(Fact f) =>
    [f.summary, for (final v in f.payload.values) '$v'].join(' ');

/// Splits text into comparable terms for English, Korean, Japanese and
/// Chinese.
/// The numbers of a text by kind ([TextTerms.numbersByKind]): calendar dates
/// and clock times, amounts, the other numbers, and among those the labelled
/// identifiers.
typedef NumberKinds = ({
  Set<String> dates,
  Set<String> times,
  Set<String> amounts,
  Set<String> ratios,
  Set<String> others,
  Set<String> ids,
});

abstract final class TextTerms {
  /// The distinct terms of [text].
  static Set<String> of(String text) {
    final terms = <String>{};
    final word = StringBuffer();
    final cjk = <int>[];

    void flushWord() {
      if (word.isNotEmpty) {
        terms.add(word.toString());
        word.clear();
      }
    }

    void flushCjk() {
      if (cjk.isEmpty) return;
      if (cjk.length == 1) {
        terms.add(String.fromCharCode(cjk.first));
      } else {
        for (var i = 0; i + 1 < cjk.length; i++) {
          terms.add(String.fromCharCodes([cjk[i], cjk[i + 1]]));
        }
      }
      cjk.clear();
    }

    for (final rune in text.runes) {
      if (_isCjk(rune)) {
        flushWord();
        cjk.add(rune);
      } else if (_isLetterOrDigit(rune)) {
        flushCjk();
        word.write(String.fromCharCode(rune).toLowerCase());
      } else {
        flushWord();
        flushCjk();
      }
    }
    flushWord();
    flushCjk();
    return terms;
  }

  /// Fraction of [queryTerms] found in [factTerms]; 0 when the query has no
  /// term.
  static double overlap(Set<String> queryTerms, Set<String> factTerms) {
    if (queryTerms.isEmpty || factTerms.isEmpty) return 0.0;
    var matched = 0;
    for (final term in queryTerms) {
      if (factTerms.contains(term)) matched++;
    }
    return matched / queryTerms.length;
  }

  /// [terms] plus the singular form of each English plural among them
  /// (`expenses` adds `expense`, `invoices` adds `invoice`, `taxes` adds
  /// `tax`), so a query in the plural touches a fact written in the singular.
  /// A host passes this as a query term expander; the package applies no
  /// language rule by itself.
  static Set<String> withEnglishSingulars(Set<String> terms) {
    final out = <String>{...terms};
    for (final t in terms) {
      if (t.length < 4 || !RegExp(r'^[a-z]+s$').hasMatch(t)) continue;
      if (t.endsWith('ss')) continue;
      if (t.endsWith('ies') && t.length > 4) {
        out.add('${t.substring(0, t.length - 3)}y');
      } else if (RegExp(r'(ches|shes|xes|zes|sses)$').hasMatch(t)) {
        out.add(t.substring(0, t.length - 2));
      } else {
        out.add(t.substring(0, t.length - 1));
      }
    }
    return out;
  }

  /// A rough token count for a budget: a Han, Hiragana, Katakana or Hangul
  /// character is about one token, four characters of any other script are.
  static int estimateTokens(String text) {
    var cjk = 0, other = 0;
    for (final r in text.runes) {
      if (isCjk(r)) {
        cjk++;
      } else {
        other++;
      }
    }
    return cjk + (other / 4).ceil();
  }

  /// The numbers of [text] by kind, each in one spelling ([normalizeNumber]):
  /// `dates` are calendar dates (`2026-11-05`, `2026/11/5`, `2026.11.05`,
  /// as `2026-11-5`; a month and day without the year, `11-03`, `Nov 3`,
  /// or with the Korean, Japanese and Chinese month and day markers, as
  /// `11-3`; a range of days, `Nov 3–4`, `11-03~11-04`, or the same markers
  /// around `3~4`, as `11-3~11-4`), `times` are clock times (`10:00`);
  /// `amounts` are numbers next to a currency word or sign (`620,000 KRW`,
  /// `$12`; a Korean amount written with a ten-thousand counter is not
  /// read); `ratios` are numbers with a percent sign or word (`14.6%`);
  /// `others` are the rest (an invoice number, a count, an amount written
  /// without its currency). A date is one value, not its parts, so the year
  /// every dated fact carries is not a number two texts share. Two texts
  /// state different numbers only within a kind: a fact that names a date
  /// and a claim that names an amount say nothing against each other.
  static NumberKinds numbersByKind(String text) {
    final dates = <String>{};
    final times = <String>{};
    // An ISO timestamp (`2026-11-03T00:00:00.000Z`, the form a stored
    // `occurredAt` takes) is a date and, unless it is midnight, a time.
    var rest = text.replaceAllMapped(_iso, (m) {
      dates.add('${m.group(1)}-${normalizeNumber(m.group(2)!)}-'
          '${normalizeNumber(m.group(3)!)}');
      final h = normalizeNumber(m.group(4)!), mi = m.group(5)!;
      if (h != '0' || mi != '00') times.add('$h:$mi');
      return ' ';
    });
    rest = rest.replaceAllMapped(_date, (m) {
      final y = m.group(1)!, mo = m.group(2)!, d = m.group(3)!;
      dates.add('$y-${normalizeNumber(mo)}-${normalizeNumber(d)}');
      return ' ';
    });
    // A range of days is one value, `start~end`, read before single dates so
    // its ends are not two dates: `Nov 3–4`, a CJK month marker with
    // `3~4` and a day marker, `11-03~11-04`, `11-03~04`.
    rest = rest.replaceAllMapped(_enDateRange, (m) {
      final mo = _monthNumber(m.group(1)!);
      dates.add('$mo-${normalizeNumber(m.group(2)!)}~'
          '$mo-${normalizeNumber(m.group(3)!)}');
      return ' ';
    });
    rest = rest.replaceAllMapped(_cjkDateRange, (m) {
      final y = m.group(1) == null ? '' : '${m.group(1)}-';
      final mo = normalizeNumber(m.group(2)!);
      dates.add('$y$mo-${normalizeNumber(m.group(3)!)}~'
          '$y$mo-${normalizeNumber(m.group(4)!)}');
      return ' ';
    });
    rest = rest.replaceAllMapped(_mdRange, (m) {
      final mo = m.group(1)!, d1 = m.group(2)!, d2 = m.group(4)!;
      final mo2 = m.group(3) ?? mo;
      if (!_isMonthDay(mo, d1) || !_isMonthDay(mo2, d2)) return m.group(0)!;
      dates.add('${normalizeNumber(mo)}-${normalizeNumber(d1)}~'
          '${normalizeNumber(mo2)}-${normalizeNumber(d2)}');
      return ' ';
    });
    // Month-and-day dates of the four languages the text analysis covers:
    // the Korean, Japanese and Chinese month-and-day markers (an optional
    // year before), `December 20`, `20 December`, and the numeric `11-03`
    // (two digits each, a month and a day). Without a year the date is
    // `month-day`.
    rest = rest.replaceAllMapped(_cjkDate, (m) {
      final y = m.group(1);
      final mo = normalizeNumber(m.group(2)!), d = normalizeNumber(m.group(3)!);
      dates.add(y == null ? '$mo-$d' : '$y-$mo-$d');
      return ' ';
    });
    rest = rest.replaceAllMapped(_enDate, (m) {
      final mo = _monthNumber((m.group(1) ?? m.group(4))!);
      dates.add('$mo-${normalizeNumber((m.group(2) ?? m.group(3))!)}');
      return ' ';
    });
    rest = rest.replaceAllMapped(_monthDay, (m) {
      final mo = m.group(1)!, d = m.group(2)!;
      if (!_isMonthDay(mo, d)) return m.group(0)!;
      dates.add('${normalizeNumber(mo)}-${normalizeNumber(d)}');
      return ' ';
    });
    rest = rest.replaceAllMapped(_time, (m) {
      times.add('${normalizeNumber(m.group(1)!)}:${m.group(2)!}');
      return ' ';
    });
    final ratios = <String>{};
    rest = rest.replaceAllMapped(_ratio, (m) {
      ratios.add(normalizeNumber(m.group(1)!));
      return ' ';
    });
    final amounts = <String>{};
    rest = rest.replaceAllMapped(_amount, (m) {
      amounts.add(_scaled(normalizeNumber((m.group(1) ?? m.group(3))!),
          m.group(2) ?? m.group(4)));
      return ' ';
    });
    // Identifiers are read from what is left once dates and amounts are
    // out: a code of letters and digits (`IV-9001`, `T-77`, `A12`) or a
    // number of four or more digits that is not a year (`4471`, `9001`).
    final ids = <String>{};
    rest = rest.replaceAllMapped(_codeId, (m) {
      final code = m.group(0)!.toLowerCase();
      ids.add(code);
      // The number inside a code names the same thing written bare
      // (`IV-9001` against `invoice 9001`), when it is long enough to be one.
      final digits = RegExp(r'\d{3,}').firstMatch(code)?.group(0);
      if (digits != null) ids.add(normalizeNumber(digits));
      return ' ';
    });
    final others = <String>{};
    for (final m in _number.allMatches(rest)) {
      final raw = m.group(0)!;
      final n = normalizeNumber(raw);
      final year = int.tryParse(n);
      // A year standing alone (`In 2026, ...`) is a date: the whole year.
      if (raw.length == 4 && year != null && year >= 1900 && year <= 2100) {
        dates.add(n);
        continue;
      }
      others.add(n);
      // A number written with thousands separators (`620,000`) is a value,
      // not an identifier, however long it is.
      if (!raw.contains(',') &&
          n.length >= 4 &&
          year != null &&
          (year < 1900 || year > 2100)) {
        ids.add(n);
      }
    }
    return (
      dates: dates,
      times: times,
      amounts: amounts,
      ratios: ratios,
      others: others,
      ids: ids,
    );
  }

  /// Whether [a] and [b] can be the same day: equal; equal in month and day
  /// when either lacks the year (`11-3` against `2026-11-3`); or, when either
  /// is a range of days (`11-3~11-4`), the other falls within it (two ranges
  /// when they overlap). A range and a day are compared by month and day
  /// when either lacks the year.
  static bool sameDay(String a, String b) {
    if (a == b) return true;
    final ra = a.split('~'), rb = b.split('~');
    // Each date as (year, month, day) with 0 for a missing year; a year
    // alone is its first or last day.
    (int, int, int) read(String d, {required bool end}) {
      final p = d.split('-').map(int.parse).toList();
      if (p.length == 1) return end ? (p[0], 12, 31) : (p[0], 1, 1);
      return p.length == 3 ? (p[0], p[1], p[2]) : (0, p[0], p[1]);
    }

    final a1 = read(ra.first, end: false), a2 = read(ra.last, end: true);
    final b1 = read(rb.first, end: false), b2 = read(rb.last, end: true);
    // A year against a date without one says nothing against it.
    final yearOnly = !a.contains('-') || !b.contains('-');
    if (yearOnly && (a1.$1 == 0 || b1.$1 == 0)) return true;
    final partial = a1.$1 == 0 || b1.$1 == 0;
    int key((int, int, int) d) =>
        (partial ? 0 : d.$1) * 10000 + d.$2 * 100 + d.$3;
    return key(a1) <= key(b2) && key(b1) <= key(a2);
  }

  static int _monthNumber(String name) =>
      _months.indexWhere((n) => name.toLowerCase().startsWith(n)) + 1;

  static bool _isMonthDay(String month, String day) {
    final mo = int.parse(month), d = int.parse(day);
    return mo >= 1 && mo <= 12 && d >= 1 && d <= 31;
  }

  static final RegExp _iso = RegExp(
      r'\b(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?');
  static final RegExp _date =
      RegExp(r'\b(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?!\d)');
  static final RegExp _time = RegExp(r'(?<![\w:])(\d{1,2}):(\d{2})(?![\d:])');
  static final RegExp _codeId = RegExp(
      r'\b(?:[A-Za-z]+-\d+[A-Za-z0-9-]*|[A-Za-z]+\d+[A-Za-z0-9]*|\d+[A-Za-z]+\d[A-Za-z0-9]*)\b');
  static final RegExp _cjkDate =
      RegExp(r'(?:(\d{4})\s*[년年]\s*)?(\d{1,2})\s*[월月]\s*(\d{1,2})\s*[일日]');
  static const List<String> _months = [
    'jan', 'feb', 'mar', 'apr', 'may', 'jun', //
    'jul', 'aug', 'sep', 'oct', 'nov', 'dec',
  ];
  static final RegExp _enDate = RegExp(
      '\\b($_monthName)\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b'
      '|\\b(\\d{1,2})(?:st|nd|rd|th)?\\s+($_monthName)\\b',
      caseSensitive: false);
  static const String _monthName =
      r'jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?';
  static const String _rangeDash = r'\s*[–—~-]\s*';
  // `Nov 3–4`, `November 3 - 4`.
  static final RegExp _enDateRange = RegExp(
      '\\b($_monthName)\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?$_rangeDash'
      '(\\d{1,2})(?:st|nd|rd|th)?\\b',
      caseSensitive: false);
  // A CJK month marker, a range of days and a day marker, an optional
  // year marker before.
  static final RegExp _cjkDateRange = RegExp(
      '(?:(\\d{4})\\s*[년年]\\s*)?(\\d{1,2})\\s*[월月]\\s*(\\d{1,2})$_rangeDash'
      '(\\d{1,2})\\s*[일日]');
  // `11-03~11-04`, `11-03~04`, `11/03–11/04` (a dash between two numeric
  // dates would read as their separator, so the range mark is `~` or a
  // dash other than the hyphen).
  static final RegExp _mdRange = RegExp(
      r'(?<![\d/.-])(\d{2})[-/](\d{2})\s*[–—~]\s*(?:(\d{2})[-/])?(\d{2})(?![\d/.-])');
  // `11-03`, `11/03`: a month and a day, two digits each.
  static final RegExp _monthDay =
      RegExp(r'(?<![\d/.-])(\d{2})[-/](\d{2})(?![\d/.-])');
  // `14.6%`, `15 percent`, or a number with the Korean or Japanese word for
  // percent.
  static final RegExp _ratio = RegExp(
      r'(\d+(?:[.,]\d+)*)\s*(?:%|％|percent(?![a-z])|퍼센트|パーセント)',
      caseSensitive: false);
  static const String _currency =
      r'krw|usd|eur|jpy|cny|gbp|won|dollars?|euros?|yen|yuan|원|달러|유로|엔|위안|円|元|₩|\$|€|¥|£';
  static final RegExp _amount = RegExp(
      '(?:(?:$_currency)\\s*(\\d+(?:[.,]\\d+)*)\\s*([kmb])?(?![a-z]))'
      '|(?:(\\d+(?:[.,]\\d+)*)\\s*([kmb])?\\s*(?:$_currency)(?![a-z]))',
      caseSensitive: false);

  /// [number] times its magnitude letter (`k` thousand, `m` million, `b`
  /// billion), so `10M KRW` and `10,000,000 KRW` are one amount.
  static String _scaled(String number, String? magnitude) {
    if (magnitude == null) return number;
    final factor = switch (magnitude.toLowerCase()) {
      'k' => 1000,
      'm' => 1000000,
      _ => 1000000000,
    };
    final value = (double.tryParse(number) ?? 0) * factor;
    return value == value.roundToDouble()
        ? value.round().toString()
        : value.toString();
  }

  static final RegExp _currencyWord =
      RegExp('^(?:$_currency)\$', caseSensitive: false);

  /// Whether [term] is a currency word or sign (`krw`, `won`, `dollars`):
  /// part of an amount, not a word that says what a text is about.
  static bool isCurrencyWord(String term) => _currencyWord.hasMatch(term);

  /// The identifiers of [text]: a code of letters and digits (`IV-9001`,
  /// `T-77`, `A12`) or a number of four or more digits that is not a year
  /// and is written without thousands separators (`4471`, `9001`), read once
  /// dates and amounts are out. A short bare number (`invoice 7`, `at 10`,
  /// `3 items`) and a number with separators (`620,000`) are values, not
  /// identifiers: they tell things apart only through the words around
  /// them. Two texts whose identifiers share nothing are about different
  /// things whatever words they share.
  static Set<String> labelledIdentifiers(String text) =>
      numbersByKind(text).ids;

  /// The numbers in [text] in one spelling: thousands commas removed and
  /// leading zeros dropped (`08` and `8` are the same day; `1,000` is `1000`;
  /// `0` and `3.5` stay as they are).
  static Set<String> numbersOf(String text) => {
        for (final m in _number.allMatches(text)) normalizeNumber(m.group(0)!),
      };

  /// [raw] with thousands commas removed and the leading zeros of its whole
  /// part dropped (`007.050` is `7.050`: the fraction keeps its zeros).
  static String normalizeNumber(String raw) {
    final parts = raw.replaceAll(',', '').split('.');
    parts[0] = parts[0].replaceFirst(RegExp(r'^0+(?=\d)'), '');
    return parts.join('.');
  }

  static final RegExp _number = RegExp(r'\d+(?:[.,]\d+)*');

  /// Whether [r] is a Han, Hiragana, Katakana or Hangul code point: the
  /// scripts that do not separate words with spaces.
  static bool isCjk(int r) => _isCjk(r);

  static bool _isCjk(int r) =>
      (r >= 0x4E00 && r <= 0x9FFF) || // CJK unified ideographs
      (r >= 0x3400 && r <= 0x4DBF) || // extension A
      (r >= 0x20000 && r <= 0x2A6DF) || // extension B
      (r >= 0xF900 && r <= 0xFAFF) || // compatibility ideographs
      (r >= 0x3040 && r <= 0x309F) || // Hiragana
      (r >= 0x30A0 && r <= 0x30FF) || // Katakana
      (r >= 0x31F0 && r <= 0x31FF) || // Katakana phonetic extensions
      (r >= 0xAC00 && r <= 0xD7AF) || // Hangul syllables
      (r >= 0x1100 && r <= 0x11FF) || // Hangul Jamo
      (r >= 0x3130 && r <= 0x318F); // Hangul compatibility Jamo

  static final RegExp _letterOrDigit = RegExp(r'[\p{L}\p{N}]', unicode: true);

  /// Whether [r] is a letter or a digit in any script.
  static bool isLetterOrDigit(int r) => _isLetterOrDigit(r);

  static bool _isLetterOrDigit(int r) =>
      _letterOrDigit.hasMatch(String.fromCharCode(r));
}
