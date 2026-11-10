/// ResponseValidationService - the gate between a model's answer and the user
/// (FR-CTX-003).
///
/// The answer is split into claims, each claim is checked against the facts of
/// the workspace, claims that contradict a fact are found, and an output
/// policy decides what the answer may say. The checks are deterministic text
/// checks over the stored facts: a claim is supported when a fact covers its
/// words and every number it states; it is conflicting when a fact about the
/// same thing states other numbers, or states the opposite of a word the
/// claim states (`paid` against `unpaid`, `open` against `closed`, a word
/// against the same word under `not`). A host with a model can pass its own
/// extractor or checker for the cases text cannot decide.
///
/// The sanitized answer keeps the original text and adds an inline note after
/// each claim it could not stand behind.
library;

import 'dart:math' as math;
import '../domain/entities/claim.dart';
import '../domain/entities/fact.dart';
import '../domain/entities/response_validation.dart';
import '../domain/entities/scale.dart';
import '../ports/response_validation_port.dart';
import '../ports/scale_port.dart';
import '../ports/storage_port.dart';
import 'id_generator.dart';
import 'claim_calculation.dart';
import 'common_terms.dart';
import 'scale_reader.dart';
import 'text_terms.dart';

/// A sentence of the answer and where it starts.
class ClaimSpan {
  const ClaimSpan(this.text, this.start, this.end);
  final String text;
  final int start, end;
}

/// Split [text] into claim-sized sentences (`.`, `!`, `?`, `。`, `！`, `？`,
/// line breaks), ignoring fragments shorter than [minLength] characters.
List<ClaimSpan> extractClaimSpans(String text, {int minLength = 8}) {
  final out = <ClaimSpan>[];
  final ends = RegExp(r'[.!?。！？]+(?=\s|$)|[.!?。！？]+$|\n+');
  var cursor = 0;
  for (final m in ends.allMatches(text)) {
    final raw = text.substring(cursor, m.start);
    final trimmed = raw.trim();
    if (trimmed.length >= minLength) {
      final lead = raw.length - raw.trimLeft().length;
      out.add(
          ClaimSpan(trimmed, cursor + lead, cursor + lead + trimmed.length));
    }
    cursor = m.end;
  }
  final tail = text.substring(cursor);
  if (tail.trim().length >= minLength) {
    final lead = tail.length - tail.trimLeft().length;
    out.add(ClaimSpan(
        tail.trim(), cursor + lead, cursor + lead + tail.trim().length));
  }
  return out;
}

final RegExp _number = RegExp(r'\d+(?:[.,]\d+)*');

/// What the output policy does with claims no fact supports.
enum UnsupportedPolicy {
  /// Keep them, marked `speculation`, with the reason; the answer is flagged
  /// `needsReview` when many are unsupported.
  speculation,

  /// An answer with any unsupported claim fails.
  reject,
}

/// What the answer's verdict is when a claim has both a fact that supports it
/// and a fact that contradicts it: the stored facts disagree with each other,
/// and the gate does not pick a side.
enum DisagreementPolicy {
  /// The answer needs review (the claim stays `conflicting`).
  needsReview,

  /// The answer fails, as for any other conflict.
  fail,
}

/// A further place the gate reads facts from when it checks an answer: a
/// store and the workspace in it (a workspace shared into the answering one,
/// or above it), optionally limited to some fact types (a share of some
/// kinds only). The read scope of a check is the read scope the answer was
/// composed from.
class ValidationReadScope {
  const ValidationReadScope({
    required this.facts,
    required this.workspaceId,
    this.factTypes,
    this.entities,
  });

  /// The store the facts are read from.
  final FactStoragePort facts;

  /// The workspace within that store.
  final String workspaceId;

  /// Only these fact types are read; null reads every type.
  final List<String>? factTypes;

  /// Where the names of these facts' linked entities are read; null reads
  /// them from the service's own entity store.
  final EntityStoragePort? entities;
}

/// The values the response gate judges by. The package ships the mechanism;
/// the words that carry judgement (opinion and negation markers, opposite
/// pairs, negation prefixes) are the host's: the default constructor lists
/// none, so a text check that needs them is off until the host supplies its
/// language and domain. [ResponsePolicy.multilingual] is a ready-made set for
/// English, Korean, Japanese and Chinese a host opts into.
class ResponsePolicy {
  const ResponsePolicy({
    this.minSupportOverlap = 0.6,
    this.minConflictOverlap = 0.5,
    this.minAnchoredOverlap = 0.4,
    this.minComposedOverlap = 0.5,
    this.unsupported = UnsupportedPolicy.speculation,
    this.maxUnsupportedRatio = 0.5,
    this.onDisagreement = DisagreementPolicy.needsReview,
    this.commonTermShare = 0.5,
    this.commonTermMinFacts = 10,
    this.excludeFactTypes = const [],
    this.calculationConstants = const ['100'],
    this.requireCalculations = false,
    this.contradictionPairs = const [],
    this.negationPrefixes = const [],
    this.opinionMarkers = const [],
    this.negationMarkers = const [],
    this.addresseeWords = const [],
    this.countWords = const {},
    this.onlyMarkers = const [],
    this.termForms,
  });

  /// The policy with the package's word lists for English, Korean, Japanese
  /// and Chinese: [multilingualOpinionMarkers], [multilingualNegationMarkers],
  /// [multilingualContradictionPairs] and the English negation prefixes `un`
  /// and `non`. A host that wants other words builds a [ResponsePolicy] with
  /// its own lists.
  const ResponsePolicy.multilingual({
    this.minSupportOverlap = 0.6,
    this.minConflictOverlap = 0.5,
    this.minAnchoredOverlap = 0.4,
    this.minComposedOverlap = 0.5,
    this.unsupported = UnsupportedPolicy.speculation,
    this.maxUnsupportedRatio = 0.5,
    this.onDisagreement = DisagreementPolicy.needsReview,
    this.commonTermShare = 0.5,
    this.commonTermMinFacts = 10,
    this.excludeFactTypes = const [],
    this.calculationConstants = const ['100'],
    this.requireCalculations = false,
  })  : contradictionPairs = multilingualContradictionPairs,
        negationPrefixes = const ['un', 'non'],
        opinionMarkers = multilingualOpinionMarkers,
        negationMarkers = multilingualNegationMarkers,
        addresseeWords = multilingualAddresseeWords,
        countWords = multilingualCountWords,
        onlyMarkers = multilingualOnlyMarkers,
        termForms = TextTerms.withEnglishSingulars;

  /// Number words of English, Korean, Japanese and Chinese, one to ten.
  static const Map<String, int> multilingualCountWords = {
    'one': 1, 'two': 2, 'three': 3, 'four': 4, 'five': 5, //
    'six': 6, 'seven': 7, 'eight': 8, 'nine': 9, 'ten': 10,
    '하나': 1, '두': 2, '둘': 2, '세': 3, '셋': 3, //
    '一つ': 1, '二つ': 2, '三つ': 3, '一件': 1, '二件': 2, '三件': 3,
    '一个': 1, '两个': 2, '三个': 3, '一张': 1, '两张': 2, '三张': 3,
  };

  /// Words that say a thing is all there is: English, Korean, Japanese and
  /// Chinese.
  static const List<String> multilingualOnlyMarkers = [
    'only', 'sole', //
    '유일', '뿐',
    'だけ', 'のみ', '唯一',
    '只有', '仅有',
  ];

  /// Number words: a claim that states one of them, or a digit, before a
  /// thing ("two unpaid invoices") states how many the record holds.
  final Map<String, int> countWords;

  /// Words that say a thing is all there is ("the only unpaid invoice"):
  /// a count of one unless a number follows.
  final List<String> onlyMarkers;

  /// The other forms of a word a fact may hold it in (a plural's singular),
  /// for counting; none when null.
  final Set<String> Function(Set<String> terms)? termForms;

  /// Second-person words of English, Korean, Japanese and Chinese: a claim
  /// holding one is about the people it addresses (`validate(addressees:)`).
  static const List<String> multilingualAddresseeWords = [
    'you', 'your', 'yours', 'yourself', //
    '당신', '귀하', '회원님', '고객님',
    'あなた', '貴方',
    '你', '您',
  ];

  /// Second-person words: a claim holding one is about the people the
  /// answer addresses, the entity ids the host passes as
  /// `validate(addressees:)`. Empty: no claim is read as addressed.
  final List<String> addresseeWords;

  /// Opposite pairs for English and Korean (payment, state, approval,
  /// completion, availability, validity, outcome).
  static const List<(String, String)> multilingualContradictionPairs = [
    ('paid', 'unpaid'), ('open', 'closed'), ('resolved', 'unresolved'),
    ('active', 'inactive'), ('approved', 'rejected'),
    ('complete', 'incomplete'), ('completed', 'incompleted'),
    ('available', 'unavailable'), ('enabled', 'disabled'),
    ('valid', 'invalid'), ('present', 'absent'), ('passed', 'failed'),
    ('accepted', 'declined'), ('confirmed', 'cancelled'),
    ('지급', '미지급'), ('완료', '미완료'), ('승인', '반려'), ('승인', '거절'),
    ('해결', '미해결'), ('유효', '무효'), ('성공', '실패'), ('가능', '불가능'),
    ('납부', '미납'), ('결제', '미결제'), ('도착', '미도착'), //
  ];

  /// Phrases that mark an opinion, for English, Korean, Japanese and Chinese.
  static const List<String> multilingualOpinionMarkers = [
    'i think', 'maybe', 'perhaps', 'probably', 'might', 'could be',
    '아마', '것 같', '생각', 'かもしれ', '思う', '也许', '可能', //
  ];

  /// Phrases that negate a sentence, for English, Korean, Japanese and
  /// Chinese.
  static const List<String> multilingualNegationMarkers = [
    'not ', "n't ", 'never ', ' no ', 'none ', 'cannot ', 'without ',
    '않', '안 ', '못 ', '없', '아니', 'ない', 'ません', 'なかった', '不', '没', '未', //
  ];

  /// What the answer's verdict is when a claim is both supported and
  /// contradicted by stored facts.
  final DisagreementPolicy onDisagreement;

  /// A claim word that occurs in this share or more of the workspace's facts
  /// (`KRW`, `the`) cannot anchor the claim to a fact: a short claim whose
  /// only shared word is such a word is not about that fact. Counted the
  /// same way as the context builder's common words
  /// (`FactTermFrequency`, or one read of the facts), and only once the
  /// workspace holds [commonTermMinFacts] facts. 1.0 lets every word anchor.
  final double commonTermShare;

  /// The number of facts a workspace needs before a word can be common.
  final int commonTermMinFacts;

  /// Fact types the gate does not compare claims with: a host's record
  /// types (its members, its settings) that are stored as facts but are not
  /// knowledge an answer is checked against. The same list a host gives the
  /// context builder's `excludeFactTypes`.
  final List<String> excludeFactTypes;

  /// The numbers a stated calculation may use besides the cited facts'
  /// values (`100`, for a percentage), in one spelling.
  final List<String> calculationConstants;

  /// Whether a claim about a recorded thing that states a value no fact and
  /// no verified calculation holds, beside a value a fact holds, contradicts
  /// (the host asks its model to state its calculations). Off: such a claim
  /// stays unverified, since a correct figure worked out silently looks the
  /// same.
  final bool requireCalculations;

  /// Phrases that negate a sentence. The anchored rule ([minAnchoredOverlap])
  /// applies only when the claim and the fact agree on negation: a claim with
  /// a marker is not supported by a fact without one, nor the other way round,
  /// at the lowered share (the full [minSupportOverlap] rule still applies).
  /// A host lists the markers of its language and domain; negation carried
  /// by a word rather than a phrase is covered by [contradictionPairs] and
  /// [negationPrefixes].
  final List<String> negationMarkers;

  /// Words that state opposites, `(word, its opposite)`: `paid` / `unpaid`,
  /// `open` / `closed`, and the Korean pairs for payment, completion and
  /// approval. A claim that states one side of a pair
  /// and a fact about the same thing (see [minConflictOverlap]) that states
  /// the other side contradict each other; a word under a negation marker
  /// (`not paid`) counts as its opposite. An alphabetic word is matched as a
  /// whole word, a CJK word anywhere in the text (a Korean opposite often
  /// contains the word it negates, so the side that holds the longer word
  /// holds that side only). Empty
  /// switches the check off.
  final List<(String, String)> contradictionPairs;

  /// Prefixes that turn an alphabetic word into its opposite (`unpaid`,
  /// `nonpayment`): a claim with `un` + word against a fact with the bare
  /// word is a pair like one listed in [contradictionPairs]. Empty switches
  /// the prefix rule off.
  final List<String> negationPrefixes;

  /// Share of the claim's words a fact must contain to support it.
  final double minSupportOverlap;

  /// Share of the claim's words a fact must contain to support a claim whose
  /// every number the fact states and which shares a non-number word with it.
  /// The numbers anchor the claim, so reworded sentences in languages that
  /// split into many word pieces still count as supported.
  final double minAnchoredOverlap;

  /// Share of a composed sentence's non-number words the facts it was
  /// composed from must hold together (its numbers they must hold all of).
  final double minComposedOverlap;

  /// Share of the claim's non-number words a fact must contain to be the fact
  /// the claim is about, so that different numbers mean a conflict.
  final double minConflictOverlap;
  final UnsupportedPolicy unsupported;

  /// Above this share of unsupported claims the answer needs review.
  final double maxUnsupportedRatio;

  /// Phrases that make a sentence an opinion or a guess rather than a claim of
  /// fact: such a sentence is not checked and not flagged.
  final List<String> opinionMarkers;
}

/// Splits an answer into claims; replaceable by the host (a model).
typedef ClaimSplitter = Future<List<ClaimSpan>> Function(String responseText);

class ResponseValidationService {
  ResponseValidationService({
    required FactStoragePort facts,
    required ContextStoragePort context,
    ResponseValidationStoragePort? store,
    this.policy = const ResponsePolicy(),
    this.splitter,
    this.scales,
    this.language,
    this.entities,
    DateTime Function()? clock,
  })  : _facts = facts,
        _context = context,
        store = store ?? ResponseValidationStore(),
        _clock = clock ?? DateTime.now;

  final FactStoragePort _facts;
  final ContextStoragePort _context;
  final ResponseValidationStoragePort store;
  final ResponsePolicy policy;
  final ClaimSplitter? splitter;

  /// The host's scales (DDD 24): a claim's qualitative words and a fact's
  /// values are compared in value space through them. Without one, no word
  /// is read as a value.
  final ScalePort? scales;

  /// The language whose scale words are looked for; every language when
  /// null.
  final String? language;

  /// Where the names of the facts' linked entities are read, so a fact
  /// about one entity is not compared with a claim about another. Without
  /// it, who a text is about is not read.
  final EntityStoragePort? entities;
  final DateTime Function() _clock;

  String _factText(Fact f) => factSearchText(f);

  /// What a fact says in words: its summary and the sentences among its data
  /// fields (a string with a space in it, at any depth: the engine writes a
  /// confirmed statement's words into its `text` field and keeps the summary
  /// short). A field that is a number, or a token without a space (an
  /// identifier, a date), is data: its bare numbers confirm a claim but
  /// contradict none.
  static String _saidText(Fact f) {
    final out = <String>[f.summary];
    void walk(Object? v) {
      if (v is String) {
        if (v.trim().contains(RegExp(r'\s'))) out.add(v);
      } else if (v is Map) {
        v.values.forEach(walk);
      } else if (v is Iterable) {
        v.forEach(walk);
      }
    }

    f.payload.values.forEach(walk);
    return out.join(' ');
  }

  /// A sentence that introduces what follows (ends with a colon) or asks
  /// (ends with a question mark) states nothing to check, in any language;
  /// nor does a heading: a line marked as one (`## Finance`), or a line
  /// that is one emphasised phrase (`**Finance**`) and no sentence.
  static bool _assertsNothing(String text, ClaimSpan span) {
    final t = span.text.replaceFirst(_trailingMarks, '');
    if (t.endsWith(':') || t.endsWith('\uFF1A')) return true;
    if (_heading.hasMatch(span.text)) return true;
    // A Markdown table's separator line, and its header row (the row right
    // above a separator): format, not a statement.
    if (_tableRule.hasMatch(span.text)) return true;
    if (span.text.startsWith('|')) {
      final nextLine = text.indexOf('\n', span.end);
      if (nextLine >= 0) {
        final after = text.substring(nextLine + 1);
        final line = after.split('\n').first.trim();
        if (_tableRule.hasMatch(line)) return true;
      }
    }
    if (span.end >= text.length) return false;
    final next = text[span.end];
    return next == '?' || next == '\uFF1F';
  }

  /// [span] read with what it belongs to: a list item that names a field
  /// (`- Status: Unpaid`) under a heading (`**Invoice IV-9001**`, `## …`),
  /// with the heading's words in front; any other span as it is. The
  /// heading is the nearest heading line above, with only list items
  /// between.
  static ClaimSpan _inContext(String text, ClaimSpan span) {
    if (!_labelItem.hasMatch(span.text)) return span;
    final lines = text.substring(0, span.start).split('\n');
    // The span's own line is the last one; walk up past list items.
    for (var i = lines.length - 2; i >= 0; i--) {
      final line = lines[i].trim();
      if (line.isEmpty) return span;
      if (_heading.hasMatch(line)) {
        final words = line.replaceAll(RegExp(r'^#+\s*|[*_]'), '').trim();
        return ClaimSpan('$words ${span.text}', span.start, span.end);
      }
      if (!_listItem.hasMatch(line)) return span;
    }
    return span;
  }

  // A list item: `- …`, `* …`, `1. …`.
  static final RegExp _listItem = RegExp(r'^(?:[-*+]|\d+[.)])\s+');
  // A list item that names a field: `- Status: Unpaid`, `- **Due**: 11-20`.
  static final RegExp _labelItem =
      RegExp(r'^(?:[-*+]|\d+[.)])\s+[*_]*[^:：\s][^:：]{0,40}?[*_]*[:：]\s*\S');

  // A Markdown table separator line: `|---|:--:|`.
  static final RegExp _tableRule =
      RegExp(r'^\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?$');
  // Markdown emphasis closing a line (`**Finance:**`), so the colon is seen.
  static final RegExp _trailingMarks = RegExp(r'[*_]+$');
  // A Markdown heading, or a whole line emphasised with nothing in it that
  // ends a sentence: a title, in any language.
  static final RegExp _heading = RegExp(
      r'^#{1,6}\s+\S.*$|^(\*\*|__|\*|_)(?![*_])[^.!?\u3002\uFF01\uFF1F]*?\1$',
      unicode: true);

  bool _isOpinion(String s) {
    final lower = s.toLowerCase();
    return policy.opinionMarkers.any(lower.contains);
  }

  /// Whether [s] carries one of the policy's negation markers. The text is
  /// padded with spaces so a marker that needs a boundary (`' no '`) is found
  /// at the ends too.
  bool _negated(String s) {
    final lower = ' ${s.toLowerCase()} ';
    return policy.negationMarkers.any(lower.contains);
  }

  /// Whether [text] (lower-cased, with [terms]) states [word]: an alphabetic
  /// word as a whole term, a CJK word anywhere in the text.
  // A number keeps its separators (`727,800`, `2026-11-03`, `10:00`) so a
  // part of it is never read as a count.
  static final RegExp _countToken =
      RegExp(r"\d+(?:[.,:/-]\d+)*|[\p{L}\p{N}]+(?:['’]\p{L}+)?", unicode: true);
  static final RegExp _letter = RegExp(r'\p{L}', unicode: true);
  static final RegExp _digits = RegExp(r'^\d{1,4}$');

  /// The number [token] states: a digit, or one of the policy's count words.
  int? _countOf(String token) =>
      policy.countWords[token] ??
      (_digits.hasMatch(token) ? int.parse(token) : null);

  /// Whether [token] is one of the policy's "only" markers (a CJK marker
  /// anywhere in the token).
  bool _isOnly(String token) => policy.onlyMarkers.any(
      (m) => TextTerms.isCjk(m.runes.first) ? token.contains(m) : token == m);

  /// The count [text] states of a thing the record holds, and the facts of
  /// [facts] (id, lower-cased text, terms) that hold it: the longest run of
  /// two or more words right after the count that some fact holds together.
  /// Null when the text states no count, or no fact holds such a run.
  ({int stated, List<String> factIds, String thing, bool oneWord})? _countClaim(
      String text,
      List<(String, String, Set<String>)> facts,
      Set<String> common) {
    // A count reads within its clause: no mark between the count and the
    // thing (`for this reply only, the price ...` counts nothing).
    for (final clause in text.toLowerCase().split(_clauseMark)) {
      final counted = _countInClause(clause, facts, common);
      if (counted != null) return counted;
    }
    return null;
  }

  /// Whether some fact of [facts] states a number right before [word] (a
  /// digit or a count word, the word in any form the policy gives): [word]
  /// is a unit there, so a number before it measures, not counts.
  bool _isUnit(String word, List<(String, String, Set<String>)> facts) {
    final forms = {
      word,
      ...?policy.termForms?.call({word})
    };
    for (final f in facts) {
      final tokens = [
        for (final m in _countToken.allMatches(f.$2)) m.group(0)!,
      ];
      for (var i = 1; i < tokens.length; i++) {
        final unit = forms.contains(tokens[i]) ||
            (policy.termForms?.call({tokens[i]}).any(forms.contains) ?? false);
        if (!unit) continue;
        final before = tokens[i - 1];
        if (_countOf(before) != null || _number.hasMatch(before)) return true;
      }
    }
    return false;
  }

  static final RegExp _clauseMark =
      RegExp(r'[,;:()\[\]!?.。，；：！？、]\s|[;:()\[\]，；：、]');

  ({int stated, List<String> factIds, String thing, bool oneWord})?
      _countInClause(String clause, List<(String, String, Set<String>)> facts,
          Set<String> common) {
    final tokens = [
      for (final m in _countToken.allMatches(clause)) m.group(0)!,
    ];
    bool holds((String, String, Set<String>) f, String w, bool exact) {
      final forms =
          exact || policy.termForms == null ? {w} : policy.termForms!({w});
      return forms.any((x) => ScaleReader.hasWord(f.$2, f.$3, x));
    }

    for (var i = 0; i < tokens.length; i++) {
      var stated = _countOf(tokens[i]);
      var start = i + 1;
      var exactOnly = false;
      if (stated == null && _isOnly(tokens[i])) {
        final next = i + 1 < tokens.length ? _countOf(tokens[i + 1]) : null;
        if (next != null) {
          stated = next;
          start = i + 2;
        } else {
          // "Only" without a number states one, and only of a thing named
          // in the form written: a plural matched through its singular
          // says nothing about how many.
          stated = 1;
          exactOnly = true;
        }
      }
      if (stated == null) continue;
      List<String>? ids;
      String? thing;
      for (var k = 2; start + k <= tokens.length; k++) {
        final words = tokens.sublist(start, start + k);
        // The counted thing is words: a number after a count is a value.
        if (!words.every(_letter.hasMatch)) break;
        final holding = [
          for (final f in facts)
            if (words.every((w) => holds(f, w, exactOnly))) f.$1,
        ];
        if (holding.isEmpty) break;
        ids = holding;
        thing = words.join(' ');
      }
      if (ids != null) {
        // A word that a fact puts a number in front of is a unit (`5 km`,
        // `three years`, `five years`): the count is a measure of it, not a
        // count of facts, whatever number the facts state.
        if (_isUnit(tokens[start], facts)) continue;
        return (stated: stated, factIds: ids, thing: thing!, oneWord: false);
      }
      // "Only" before one word the scope's facts do not all hold (`the only
      // invoice`): the facts holding that word, in the form written. It can
      // support the claim, never contradict it — one word may name many
      // things (`the only time`).
      if (exactOnly && start < tokens.length) {
        final w = tokens[start];
        if (_letter.hasMatch(w) && !common.contains(w)) {
          final holding = [
            for (final f in facts)
              if (holds(f, w, true)) f.$1,
          ];
          if (holding.isNotEmpty) {
            return (stated: 1, factIds: holding, thing: w, oneWord: true);
          }
        }
      }
    }
    return null;
  }

  static bool _hasWord(String lowerText, Set<String> terms, String word) =>
      TextTerms.isCjk(word.runes.first)
          ? lowerText.contains(word)
          : terms.contains(word);

  /// Whether an occurrence of alphabetic [word] in [lowerText] stands under a
  /// negation marker within the two words before it (`not paid`, `is not yet
  /// paid`, `wasn't paid`). A CJK word is never read this way.
  bool _locallyNegated(String lowerText, String word) {
    if (TextTerms.isCjk(word.runes.first)) return false;
    final markers = {
      for (final m in policy.negationMarkers)
        if (!TextTerms.isCjk(m.trim().runes.first)) m.trim(),
    };
    final words = lowerText.split(RegExp(r'[^a-z0-9\x27]+'));
    for (var i = 0; i < words.length; i++) {
      if (words[i] != word) continue;
      for (var j = i - 1; j >= 0 && j >= i - 2; j--) {
        final w = words[j];
        if (markers.contains(w) || w.endsWith("n't")) return true;
      }
    }
    return false;
  }

  /// Which side of [pair] [lowerText] states: `+` for the first word, `-` for
  /// the second, the opposite when the word stands under a negation marker,
  /// null when it states neither or both.
  String? _polarity(
      String lowerText, Set<String> terms, (String, String) pair) {
    final (pos, neg) = pair;
    final hasNeg = _hasWord(lowerText, terms, neg);
    final hasPos = _hasWord(lowerText, terms, pos) &&
        !(hasNeg && neg.contains(pos) && TextTerms.isCjk(pos.runes.first));
    if (hasNeg && hasPos) return null;
    if (hasNeg) return _locallyNegated(lowerText, neg) ? '+' : '-';
    if (hasPos) return _locallyNegated(lowerText, pos) ? '-' : '+';
    return null;
  }

  /// How the claim and the fact relate on the word pairs both state, from
  /// [ResponsePolicy.contradictionPairs] and from the
  /// [ResponsePolicy.negationPrefixes] applied to the words of either text:
  /// `opposite` names the first pair on which they state opposites
  /// (`paid/unpaid`), `agreed` is true when they state the same side of at
  /// least one pair and no opposite.
  ({String? opposite, bool agreed}) _pairRelation(String claimText,
      Set<String> claimTerms, String factText, Set<String> factTerms) {
    final claimLower = claimText.toLowerCase();
    final factLower = factText.toLowerCase();
    final pairs = <(String, String)>[
      ...policy.contradictionPairs,
      for (final prefix in policy.negationPrefixes)
        for (final t in {...claimTerms, ...factTerms})
          if (t.startsWith(prefix) &&
              t.length >= prefix.length + 3 &&
              !TextTerms.isCjk(t.runes.first) &&
              !_isNumeric(t))
            (t.substring(prefix.length), t),
    ];
    var agreed = false;
    for (final pair in pairs) {
      final c = _polarity(claimLower, claimTerms, pair);
      if (c == null) continue;
      final f = _polarity(factLower, factTerms, pair);
      if (f == null) continue;
      if (f != c) return (opposite: '${pair.$1}/${pair.$2}', agreed: false);
      agreed = true;
    }
    return (opposite: null, agreed: agreed);
  }

  static bool _isNumeric(String t) => RegExp(r'^\d').hasMatch(t);

  /// Every number of [kinds], whatever its kind, in one spelling.
  static Set<String> _allNumbers(NumberKinds kinds) => {
        ...kinds.dates,
        ...kinds.times,
        ...kinds.amounts,
        ...kinds.ratios,
        ...kinds.others,
      };

  /// The values of [kinds]: its amounts and its bare numbers together. A
  /// number written without its currency (`(620,000)` in a sentence about
  /// expenses) is the amount a fact states with one (`-620000 KRW`).
  static Set<String> _values(NumberKinds kinds) =>
      {...kinds.amounts, ...kinds.others};

  /// Whether every number [claim] states is in [stated] (a date by day, the
  /// rest by value; a bare number also by an identifier of the fact). A
  /// ratio (`14.6%`) is a figure worked out from the values, not one a fact
  /// need hold: it does not block support, and it contradicts only a ratio
  /// the fact says.
  static bool _coversAllNumbers(NumberKinds claim, NumberKinds stated) =>
      claim.dates
          .every((d) => stated.dates.any((f) => TextTerms.sameDay(d, f))) &&
      claim.times.every(stated.times.contains) &&
      _values(claim)
          .every((v) => _values(stated).contains(v) || stated.ids.contains(v));

  /// Whether [stated] holds at least one of the numbers [claim] states: the
  /// fact is one of those the sentence was composed from.
  static bool _coversSomeNumber(NumberKinds claim, NumberKinds stated) =>
      claim.dates
          .any((d) => stated.dates.any((f) => TextTerms.sameDay(d, f))) ||
      claim.times.any(stated.times.contains) ||
      _values(claim)
          .any((v) => _values(stated).contains(v) || stated.ids.contains(v));

  /// Every number of [kinds] together, as one record.
  static NumberKinds _union(Iterable<NumberKinds> kinds) => (
        dates: {for (final k in kinds) ...k.dates},
        times: {for (final k in kinds) ...k.times},
        amounts: {for (final k in kinds) ...k.amounts},
        ratios: {for (final k in kinds) ...k.ratios},
        others: {for (final k in kinds) ...k.others},
        ids: {for (final k in kinds) ...k.ids},
      );

  /// Whether, within one kind of number (calendar dates, clock times,
  /// ratios, values), the claim [a] states a value the fact does not and the
  /// fact **says** one the claim does not. The fact's numbers are [fact] (its
  /// words and its data fields); those it says are [said] (its words): a
  /// number held only in a data field (a quantity in minor units, a sequence,
  /// a counter) can confirm a claim but not contradict one. A date and a
  /// time, or a date and an amount, say nothing against each other.
  static bool _statesDifferentNumbers(
      NumberKinds a, NumberKinds fact, NumberKinds said) {
    bool differ(Set<String> x, Set<String> y, Set<String> ySaid,
            bool Function(String, String) eq) =>
        x.isNotEmpty &&
        ySaid.isNotEmpty &&
        x.any((v) => !y.any((w) => eq(v, w))) &&
        ySaid.any((v) => !x.any((w) => eq(v, w)));
    bool same(String x, String y) => x == y;
    return differ(a.dates, fact.dates, said.dates, TextTerms.sameDay) ||
        differ(a.times, fact.times, said.times, same) ||
        differ(a.ratios, fact.ratios, said.ratios, same) ||
        differ(_values(a), _values(fact), _values(said), same);
  }

  /// The confirmed facts of [workspaceId] that had occurred by [at] and share
  /// a term with any of [terms] (a fact without one can neither support nor
  /// contradict a claim), from the term index when the store has one; a store
  /// without the index returns every fact and the result is the same. With
  /// [onlyFactIds] the facts are read by id instead.
  Future<List<Fact>> _candidateFacts(
    List<ValidationReadScope> scopes,
    DateTime at,
    Set<String> terms,
    Set<String>? onlyFactIds, {
    Set<String> excludeFactTypes = const {},
  }) async {
    if (onlyFactIds == null && terms.isEmpty) return const [];
    final out = <Fact>[];
    final seen = <String>{};
    for (final scope in scopes) {
      final List<Fact> facts;
      if (onlyFactIds != null) {
        facts = [
          for (final id in onlyFactIds)
            if (await scope.facts.getFact(id) case final f?) f,
        ];
      } else {
        // As the engine knew the facts at [at]: a fact superseded by a
        // correction, or retracted, by then is not compared (it would
        // support or contradict with a value the graph no longer holds).
        facts = await scope.facts.queryFacts(FactQuery(
          workspaceId: scope.workspaceId,
          status: FactStatus.confirmed,
          anyTerms: terms,
          asOf: at,
        ));
      }
      final onlyTypes = scope.factTypes;
      out.addAll([
        for (final f in facts)
          if (seen.add(f.factId) &&
              f.workspaceId == scope.workspaceId &&
              f.status == FactStatus.confirmed &&
              !f.isRetracted &&
              !excludeFactTypes.contains(f.factType) &&
              (onlyTypes == null || onlyTypes.contains(f.factType)) &&
              !f.occurredAt.isAfter(at))
            f,
      ]);
    }
    return out;
  }

  /// Validate [responseText]: extract its claims, check them against the
  /// workspace's confirmed facts as of [asOf] (default now), apply the output
  /// policy, and return the validation with its sanitized text. The claims are
  /// saved.
  Future<ResponseValidation> validate({
    required String workspaceId,
    required String responseText,
    String? responseId,
    DateTime? asOf,
    String policyVersion = '1.0.0',
    Set<String>? onlyFactIds,
    bool strict = false,
    List<String>? excludeFactTypes,
    List<ValidationReadScope> readFrom = const [],
    List<ClaimCalculation> calculations = const [],
    List<String> addressees = const [],
  }) async {
    final excluded = {...policy.excludeFactTypes, ...?excludeFactTypes};
    // The read scope: the answering workspace in this service's store, then
    // the workspaces shared into it, as the host lists them.
    final scopes = [
      ValidationReadScope(facts: _facts, workspaceId: workspaceId),
      ...readFrom,
    ];
    final started = _clock();
    final at = asOf ?? started;
    final validationId = generateId('rv');
    final spans = await (splitter?.call(responseText) ??
        Future.value(extractClaimSpans(responseText)));
    // Only the sentences that are claims are checked; the facts read are
    // those sharing a term with any of them.
    final checkedSpans = [
      for (final span in spans)
        if (!_assertsNothing(responseText, span) && !_isOpinion(span.text))
          span,
    ];
    // Read with what they belong to (a list item with its heading), so the
    // facts the heading names are read too.
    final allTerms = {
      for (final span in checkedSpans)
        ...TextTerms.of(_inContext(responseText, span).text),
    };
    final facts = await _candidateFacts(scopes, at, allTerms, onlyFactIds,
        excludeFactTypes: excluded);
    // Words common to the facts of the read scope cannot anchor a claim to
    // a fact.
    final common = await commonTermsAcross(
        [for (final s in scopes) (facts: s.facts, workspaceId: s.workspaceId)],
        allTerms,
        share: policy.commonTermShare,
        minFacts: policy.commonTermMinFacts);
    // Each fact once: its text, terms, negation, numbers by kind (its words
    // and its data fields), labelled identifiers, and the numbers it says:
    // the same less the bare numbers of its data fields (a quantity in minor
    // units, a sequence, a counter say nothing in words; a date, a time, an
    // amount with its currency or a ratio says what it is wherever it is),
    // the only ones that can contradict a claim.
    // The host's scales, once per validation; a fact's measured values are
    // those in its payload plus what its words say through the scales.
    final scaleList = scales == null
        ? const <Scale>[]
        : await scales!.scales(workspaceId: workspaceId);
    final scaleById = {for (final s in scaleList) s.scaleId: s};
    // The names of the facts' linked entities, from the entity store of the
    // scope each fact was read from: who each fact is about.
    final entityNames = <String, List<String>>{};
    final scopeEntities = {
      for (final s in readFrom.reversed) s.workspaceId: s.entities ?? entities,
      workspaceId: entities,
    };
    for (final f in facts) {
      final store = scopeEntities[f.workspaceId] ?? entities;
      if (store == null) continue;
      for (final id in f.entityRefs) {
        if (entityNames.containsKey(id)) continue;
        final e = await store.getEntity(id);
        entityNames[id] = e == null
            ? const []
            : [
                for (final n in {e.canonicalName, ...e.aliases})
                  if (n.trim().isNotEmpty) n.toLowerCase(),
              ];
      }
    }
    final indexed = [
      for (final f in facts)
        (() {
          final text = _factText(f);
          final kinds = TextTerms.numbersByKind(text);
          final said = _saidText(f);
          return (
            f,
            text,
            TextTerms.of(text),
            _negated(text),
            kinds,
            kinds.ids,
            (
              dates: kinds.dates,
              times: kinds.times,
              amounts: kinds.amounts,
              ratios: kinds.ratios,
              others: TextTerms.numbersByKind(said).others,
              ids: kinds.ids,
            ),
            {
              ...ScaleReader.read(said, scaleList, language: language),
              for (final e in factValuesOf(f).entries)
                e.key: scaleById[e.value.scaleId] == null
                    ? e.value
                    : e.value.withScale(scaleById[e.value.scaleId]!),
            },
          );
        })(),
    ];

    // The calculations the answer states, checked once: the cited facts are
    // read by id from the scope (confirmed, known at `asOf`), and every
    // operand must be one of their values or a policy constant.
    final cited = <String, NumberKinds>{
      if (calculations.isNotEmpty)
        for (final f in await _candidateFacts(
            scopes, at, const {}, {for (final c in calculations) ...c.factIds},
            excludeFactTypes: excluded))
          f.factId: TextTerms.numbersByKind(_factText(f)),
    };
    final checks = [
      for (final c in calculations)
        CalculationChecker.check(c, {
          ...policy.calculationConstants.map(TextTerms.normalizeNumber),
          for (final id in c.factIds)
            if (cited[id] != null) ...{
              ..._values(cited[id]!),
              ...cited[id]!.ratios,
              ...cited[id]!.ids,
            },
        }),
    ];

    // The facts as a count reads them: id, lower-cased text, terms.
    final countable = [
      for (final i in indexed) (i.$1.factId, i.$2.toLowerCase(), i.$3),
    ];

    final claims = <VerifiableClaim>[];
    final issues = <ValidationIssue>[];
    final notes = <ClaimSpan, String>{};
    var unsupported = 0, checked = 0;

    for (final shown in spans) {
      if (_assertsNothing(responseText, shown)) continue;
      // What the sentence says, read with what it belongs to: a list item
      // `Status: Unpaid` under the heading `**Invoice IV-9001**` is checked
      // as `Invoice IV-9001 Status: Unpaid`. The claim keeps its own words.
      final span = _inContext(responseText, shown);
      final claimId = generateId('clm');
      final now = _clock();
      if (_isOpinion(span.text)) {
        claims.add(VerifiableClaim(
          claimId: claimId,
          workspaceId: workspaceId,
          statement: shown.text,
          claimType: ClaimType.opinion,
          responseId: responseId ?? validationId,
          verificationStatus: ClaimStatus.speculation,
          confidence: 0.5,
          createdAt: now,
          metadata: {'validationId': validationId},
        ));
        continue;
      }
      checked++;
      final terms = TextTerms.of(span.text);
      final claimKinds = TextTerms.numbersByKind(span.text);
      final numbers = _allNumbers(claimKinds);
      final wordTerms = TextTerms.of(span.text.replaceAll(_number, ' '));
      // The words that can tie the claim to a fact: its non-number words
      // less the workspace's common words.
      final anchorWords = {
        for (final w in wordTerms.difference(common))
          if (!TextTerms.isCurrencyWord(w)) w,
      };
      final claimIds = claimKinds.ids;
      // The claim's qualitative words as value ranges, through the host's
      // scales (none without a scales port).
      final claimValues =
          ScaleReader.read(span.text, scaleList, language: language);
      // Who the claim is about: the known entities it names, and the people
      // it addresses when it holds a second-person word.
      final lowerClaim = span.text.toLowerCase();
      final claimEntities = {
        for (final e in entityNames.entries)
          if (e.value.any((n) => ScaleReader.hasWord(lowerClaim, terms, n)))
            e.key,
        if (addressees.isNotEmpty &&
            policy.addresseeWords
                .any((w) => ScaleReader.hasWord(lowerClaim, terms, w)))
          ...addressees,
      };
      final claimNegated = _negated(span.text);
      final supporting = <String>[];
      // (fact id, fact summary, the opposed word pair, anchored by an id).
      final conflicting = <(String, String, String?, bool)>[];
      // The facts a sentence that states several numbers may have been
      // composed from: each holds one of them and one of the claim's words,
      // and none states against it. (fact id, its terms, its numbers.)
      final parts = <(String, Set<String>, NumberKinds)>[];
      // The facts that agree on every dimension the claim measures.
      final agreeing = <String>{};
      // Facts about the recorded thing that hold one of the claim's values
      // (for `requireCalculations`), and every fact's word overlap (for the
      // nearest facts of a rewrite request).
      final beside = <String>[];
      final nearness = <(String, double)>[];
      for (final (
            fact,
            factText,
            factTerms,
            factNegated,
            factKinds,
            factIds,
            factSaid,
            factValues
          ) in indexed) {
        // A claim and a fact that each name entities and share none are
        // about different people or things: the fact neither supports nor
        // contradicts the claim. A shared entity anchors support.
        final factEntities = {
          for (final id in fact.entityRefs)
            if (entityNames[id]?.isNotEmpty ?? false) id,
        };
        final sharedEntity = factEntities.any(claimEntities.contains);
        if (claimEntities.isNotEmpty &&
            factEntities.isNotEmpty &&
            !sharedEntity) {
          continue;
        }
        final overlap = TextTerms.overlap(terms, factTerms);
        // The fact is about the same thing as the claim when it covers half
        // of the claim's anchoring words (its words less the workspace's
        // common ones), or shares a number with it (an identifier such as an
        // invoice number) and one of those words. A claim with no anchoring
        // word (`Spend: 727,800 KRW` in a ledger where every fact says KRW)
        // is about nothing in particular, so no fact contradicts it.
        final sharedAnchors = anchorWords.where(factTerms.contains).length;
        // A fact near enough to restate the claim from shares two of its
        // anchoring words (one when it has one).
        if (sharedAnchors > 0 &&
            sharedAnchors >= math.min(2, anchorWords.length)) {
          nearness.add((fact.factId, sharedAnchors / anchorWords.length));
        }
        // The two texts are about the same thing when the fact covers half
        // of the claim's anchoring words, two of them when the claim has two
        // or more (one shared word out of two, `remaining budget` against
        // `budget`, is not the same thing), or when they share an identifier
        // (a number that is neither a date nor an amount: an invoice number)
        // and one anchoring word. Dates and amounts identify nothing: every
        // entry of a day shares the day. Two texts that each name an
        // identifier and share none (invoice 8 against invoice 7) are about
        // different things whatever words they share.
        final wordOverlap =
            anchorWords.isEmpty ? 0.0 : sharedAnchors / anchorWords.length;
        // Identifiers are labelled numbers (`invoice 8`, `IV-9001`), not
        // every bare number: `at 10` against `at 11` is a value that
        // differs, which is a contradiction, not another thing.
        final sharedIds = claimIds.where(factIds.contains);
        final differentIds =
            claimIds.isNotEmpty && factIds.isNotEmpty && sharedIds.isEmpty;
        final byId = sharedIds.isNotEmpty && sharedAnchors > 0;
        final aboutSame = byId ||
            (!differentIds &&
                wordOverlap >= policy.minConflictOverlap &&
                sharedAnchors >= math.min(2, anchorWords.length));
        final relation = _pairRelation(span.text, terms, factText, factTerms);
        final opposite = relation.opposite;
        // The two agree on negation when they state the same side of a word
        // pair (`not paid` against `unpaid`); otherwise the sentence-level
        // markers decide.
        final agreeOnNegation = relation.agreed || claimNegated == factNegated;
        // Measured values of one dimension in one unit: overlapping ranges
        // agree (and anchor the claim like a shared number), disjoint ranges
        // differ; different units decide nothing.
        String? differentValue;
        var valuesAgree = false;
        for (final e in claimValues.entries) {
          final theirs = factValues[e.key];
          if (theirs == null) continue;
          if (e.value.differs(theirs)) {
            differentValue = '${e.key}: ${e.value} / $theirs';
            break;
          }
          if (e.value.overlaps(theirs)) valuesAgree = true;
        }
        // A claim that measures a dimension is about that measure: only a
        // fact that agrees on every dimension the claim states can support
        // it, as only a fact that holds every number it states can. A fact
        // silent on the colour (the leak of the same room) does not.
        final coversValues = claimValues.entries.every((e) {
          final theirs = factValues[e.key];
          return theirs != null && e.value.overlaps(theirs);
        });
        if (coversValues && claimValues.isNotEmpty) agreeing.add(fact.factId);
        if (opposite != null) {
          // The fact states the opposite of a word the claim states; it
          // cannot support the claim, and about the same thing it contradicts.
          if (aboutSame) {
            conflicting.add((fact.factId, fact.summary, opposite, byId));
          }
        } else if (differentValue != null) {
          // The fact states a value of the dimension outside the range the
          // claim's word names; about the same thing it contradicts.
          if (aboutSame) {
            conflicting.add((fact.factId, fact.summary, differentValue, byId));
          }
        } else if (numbers.isNotEmpty &&
            _statesDifferentNumbers(claimKinds, factKinds, factSaid)) {
          // The two state different numbers: within one kind of number
          // (date, time, ratio, value) each states a value the other does
          // not. About the same thing they contradict. A fact that merely
          // says less (an approval that names the date but not the amount)
          // neither supports nor contradicts, and a date against an amount
          // says nothing.
          if (aboutSame) {
            conflicting.add((fact.factId, fact.summary, null, byId));
          }
        } else if (numbers.isNotEmpty &&
            !_coversAllNumbers(claimKinds, factKinds)) {
          // The claim states a number the fact does not, and the fact states
          // nothing against it: one of the facts the sentence may have been
          // composed from, when it holds one of the numbers and one of the
          // words.
          if (sharedAnchors > 0 &&
              agreeOnNegation &&
              _coversSomeNumber(claimKinds, factKinds)) {
            parts.add((fact.factId, factTerms, factKinds));
          }
          if (sharedAnchors >= math.min(2, anchorWords.length) &&
              _coversSomeNumber(claimKinds, factKinds)) {
            beside.add(fact.factId);
          }
        } else if (coversValues &&
            (overlap >= policy.minSupportOverlap ||
                // Anchored by its numbers (all of them in the fact, which the
                // branch above guarantees here), by a shared identifier, or by
                // an agreeing measured value.
                ((numbers.isNotEmpty ||
                        sharedIds.isNotEmpty ||
                        valuesAgree ||
                        sharedEntity) &&
                    overlap >= policy.minAnchoredOverlap &&
                    anchorWords.any(factTerms.contains) &&
                    agreeOnNegation))) {
          supporting.add(fact.factId);
        }
      }
      // A fact that supports the claim holds every number the claim states,
      // so the claim is about that fact; a contradiction that rests on
      // shared words alone (no shared identifier) was about another fact
      // that merely shares its words, and is dropped. One anchored by an
      // identifier stands: the facts disagree.
      // A sentence composed from several facts (three expense lines in one
      // line of a report) is supported by them together: facts that each
      // hold one of its numbers and one of its words, whose numbers together
      // cover every number it states and whose words together cover
      // `minAnchoredOverlap` of its words.
      if (supporting.isEmpty && parts.length > 1) {
        final together = _union(parts.map((p) => p.$3));
        final words = {for (final p in parts) ...p.$2};
        // Every dimension the sentence measures is agreed by one of the parts.
        final ids = {for (final p in parts) p.$1};
        final valuesCovered = claimValues.isEmpty || ids.any(agreeing.contains);
        if (valuesCovered &&
            _coversAllNumbers(claimKinds, together) &&
            // Several facts together must cover `minComposedOverlap` of the
            // sentence's words (its numbers are covered above): a part of it
            // they do not hold (a trip beside two runs) leaves it unverified.
            TextTerms.overlap(wordTerms, words) >= policy.minComposedOverlap) {
          supporting.addAll(parts.map((p) => p.$1));
        }
      }
      // The calculations this claim states: those whose value is one of its
      // values. A failed one contradicts the claim; a verified one supports
      // it with the cited facts when, with them, every number it states is
      // accounted for.
      final claimValueKeys = {..._values(claimKinds), ...claimKinds.ratios};
      final stated = [
        for (final k in checks)
          if (claimValueKeys.contains(k.calculation.valueKey)) k,
      ];
      final usedCalculations = <Map<String, dynamic>>[];
      for (final k in stated.where((k) => !k.verified)) {
        final ids = k.calculation.factIds.where(cited.containsKey).toList();
        for (final id in ids.isEmpty ? ['calculation'] : ids) {
          conflicting.add((id, k.reason!, k.reason, true));
        }
        usedCalculations.add({...k.calculation.toJson(), 'verified': false});
      }
      final verified = stated.where((k) => k.verified).toList();
      if (supporting.isEmpty && verified.isNotEmpty && conflicting.isEmpty) {
        final ids = {
          for (final k in verified)
            for (final id in k.calculation.factIds)
              if (cited.containsKey(id)) id,
        };
        final known = _union([for (final id in ids) cited[id]!]);
        final withResults = (
          dates: known.dates,
          times: known.times,
          amounts: known.amounts,
          ratios: {
            ...known.ratios,
            for (final k in verified) k.calculation.valueKey,
          },
          others: {
            ...known.others,
            for (final k in verified) k.calculation.valueKey,
          },
          ids: known.ids,
        );
        if (_coversAllNumbers(claimKinds, withResults) &&
            claimKinds.ratios.every(withResults.ratios.contains)) {
          supporting.addAll(ids);
          for (final k in verified) {
            usedCalculations.add({...k.calculation.toJson(), 'verified': true});
          }
        }
      }
      // Required calculations: a value no fact and no verified calculation
      // holds, beside a value a fact about the same thing holds, is a figure
      // from nowhere.
      if (policy.requireCalculations &&
          supporting.isEmpty &&
          conflicting.isEmpty &&
          beside.isNotEmpty) {
        final held = {
          for (final i in indexed) ...{
            ..._values(i.$5),
            ...i.$5.ratios,
            ...i.$5.ids,
          },
          for (final k in checks)
            if (k.verified) k.calculation.valueKey,
        };
        final unexplained =
            claimValueKeys.where((v) => !held.contains(v)).toList();
        if (unexplained.isNotEmpty) {
          final why = '${unexplained.join(', ')} is in no fact and no '
              'calculation';
          for (final id in beside) {
            conflicting.add((id, why, why, true));
          }
        }
      }
      // A count of a thing the record holds: the facts holding it, counted.
      if (supporting.isEmpty && conflicting.isEmpty) {
        final counted = _countClaim(span.text, countable, common);
        if (counted != null) {
          if (counted.factIds.length == counted.stated) {
            supporting.addAll(counted.factIds);
          } else if (!counted.oneWord) {
            final why = '${counted.factIds.length} facts say '
                '${counted.thing}, not ${counted.stated}';
            for (final id in counted.factIds) {
              conflicting.add((id, why, why, true));
            }
          }
        }
      }
      if (supporting.isNotEmpty) conflicting.removeWhere((c) => !c.$4);
      final ClaimStatus status;
      String? reason;
      if (conflicting.isNotEmpty) {
        status = ClaimStatus.conflicting;
        final opposites = {
          for (final c in conflicting)
            if (c.$3 != null) c.$3!,
        };
        reason = 'conflicts with ${conflicting.map((c) => c.$1).join(', ')}'
            '${opposites.isEmpty ? '' : ' (${opposites.join(', ')})'}';
        issues.add(ValidationIssue(
          issueId: generateId('issue'),
          issueType: ValidationIssueType.contradiction,
          severity: supporting.isNotEmpty
              ? IssueSeverity.warning
              : IssueSeverity.error,
          description: '"${shown.text}" ${reason}: ${conflicting.first.$2}'
              '${supporting.isEmpty ? '' : ' (while ${supporting.join(', ')} '
                  'supports it: the facts disagree)'}',
          relatedClaimIds: [claimId],
          suggestedAction: 'State the figures of the fact instead',
        ));
        notes[shown] =
            ' [conflicts with a recorded fact: ${conflicting.first.$2}]';
      } else if (supporting.isNotEmpty) {
        status = ClaimStatus.supported;
      } else {
        unsupported++;
        reason = 'no fact supports this';
        status = policy.unsupported == UnsupportedPolicy.speculation
            ? ClaimStatus.speculation
            : ClaimStatus.unsupported;
        issues.add(ValidationIssue(
          issueId: generateId('issue'),
          issueType: ValidationIssueType.missingEvidence,
          severity: policy.unsupported == UnsupportedPolicy.reject
              ? IssueSeverity.error
              : IssueSeverity.warning,
          description: '"${shown.text}" has no supporting fact',
          relatedClaimIds: [claimId],
          suggestedAction: 'Remove it or say it is unverified',
        ));
        notes[shown] = ' [unverified]';
      }
      claims.add(VerifiableClaim(
        claimId: claimId,
        workspaceId: workspaceId,
        statement: shown.text,
        claimType: numbers.isEmpty && claimValues.isEmpty
            ? ClaimType.fact
            : ClaimType.quantitative,
        responseId: responseId ?? validationId,
        verificationStatus: status,
        supportingEvidenceIds: supporting,
        contradictingEvidenceIds: [for (final c in conflicting) c.$1],
        confidence: status == ClaimStatus.supported
            ? 1.0
            : status == ClaimStatus.conflicting
                ? 0.0
                : 0.3,
        createdAt: now,
        metadata: {
          'validationId': validationId,
          if (reason != null) 'unsupportedReason': reason,
          if (usedCalculations.isNotEmpty) 'calculations': usedCalculations,
          // The facts to restate an unsupported sentence from, most shared
          // words first.
          if (status != ClaimStatus.supported &&
              status != ClaimStatus.conflicting &&
              nearness.isNotEmpty)
            'nearestFactIds': [
              for (final n
                  in (nearness..sort((a, b) => b.$2.compareTo(a.$2))).take(3))
                n.$1,
            ],
          // Supported by one fact and contradicted by another: the facts
          // disagree; the verdict follows [ResponsePolicy.onDisagreement].
          if (status == ClaimStatus.conflicting && supporting.isNotEmpty)
            'disputed': true,
        },
      ));
    }

    for (final c in claims) {
      await _context.saveClaim(c);
    }

    // A conflict no fact disputes fails the answer; one the facts disagree on
    // follows the policy (review by default, since the gate picks no side).
    final hasConflict = claims.any((c) =>
        c.verificationStatus == ClaimStatus.conflicting &&
        (c.metadata['disputed'] != true ||
            policy.onDisagreement == DisagreementPolicy.fail));
    final hasDispute = claims.any((c) =>
        c.verificationStatus == ClaimStatus.conflicting &&
        c.metadata['disputed'] == true);
    final unsupportedRatio = checked == 0 ? 0.0 : unsupported / checked;
    // In strict mode any claim the facts do not back fails the response.
    final result = hasConflict ||
            (strict && unsupported > 0) ||
            (policy.unsupported == UnsupportedPolicy.reject && unsupported > 0)
        ? ValidationResult.failed
        : hasDispute || unsupportedRatio > policy.maxUnsupportedRatio
            ? ValidationResult.needsReview
            : ValidationResult.passed;

    final validation = ResponseValidation(
      validationId: validationId,
      workspaceId: workspaceId,
      originalResponse: responseText,
      extractedClaims: claims,
      issues: issues,
      result: result,
      sanitizedResponse: sanitize(responseText, notes),
      policyVersion: policyVersion,
      asOf: at,
      createdAt: started,
      durationMs: _clock().difference(started).inMilliseconds,
      metadata: {
        'claimCount': claims.length,
        'unsupportedRatio': unsupportedRatio,
        'checkedClaims': checked,
        'unsupportedClaims': unsupported,
        'conflictingClaims': claims
            .where((c) => c.verificationStatus == ClaimStatus.conflicting)
            .length,
        'strictMode': strict,
        if (checks.isNotEmpty) ...{
          'verifiedCalculations': checks.where((k) => k.verified).length,
          'failedCalculations': checks.where((k) => !k.verified).length,
        },
        if (onlyFactIds != null) 'againstFactCount': onlyFactIds.length,
      },
    );
    await store.save(validation);
    return validation;
  }

  /// The answer with [notes] added after the sentences they belong to. The
  /// original wording is untouched; notes go in from the end so offsets hold.
  static String sanitize(String text, Map<ClaimSpan, String> notes) {
    final ordered = notes.entries.toList()
      ..sort((a, b) => b.key.end.compareTo(a.key.end));
    var out = text;
    for (final e in ordered) {
      out = out.substring(0, e.key.end) + e.value + out.substring(e.key.end);
    }
    return out;
  }
}
