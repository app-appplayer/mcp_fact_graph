/// ReportService - reports and exports built from views, saved as artifacts
/// (FR-VIEW-002).
///
/// A report's figures come from the views it is built on and nowhere else: the
/// service renders them itself (markdown, html, json, csv) and a host's
/// narrator, usually a model, may only add a clearly separate narrative
/// section. Every artifact records what it was built from (`asOf`, policy
/// version, input views and their versions, parameters, a hash of all of that),
/// so the same request returns the same artifact and [reproduce] can prove a
/// saved report still matches its sources.
///
/// Where the content bytes live is the host's: the service writes them through
/// an [ArtifactContentStore] (in memory by default).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/entities/artifact.dart';
import '../domain/entities/view.dart';
import '../ports/storage_port.dart';
import 'id_generator.dart';

/// Where artifact content is kept; [put] returns the reference stored in
/// `Artifact.contentRef`.
abstract class ArtifactContentStore {
  Future<String> put(String artifactId, String content, String format);
  Future<String?> get(String contentRef);
  Future<void> delete(String contentRef);
}

class InMemoryArtifactContentStore implements ArtifactContentStore {
  final Map<String, String> _content = {};

  @override
  Future<String> put(String artifactId, String content, String format) async {
    final ref = 'mem://$artifactId.$format';
    _content[ref] = content;
    return ref;
  }

  @override
  Future<String?> get(String contentRef) async => _content[contentRef];

  @override
  Future<void> delete(String contentRef) async {
    _content.remove(contentRef);
  }
}

/// Writes the narrative of a report from its views; text only. Supplied by the
/// host.
typedef ReportNarrator = Future<String> Function(
  List<View> views,
  Map<String, dynamic> options,
);

/// A materialized report.
class ReportResult {
  const ReportResult({
    required this.artifact,
    required this.content,
    required this.reused,
  });

  final Artifact artifact;
  final String content;

  /// True when an artifact with the same inputs already existed and was
  /// returned instead of a new one.
  final bool reused;

  /// What is needed to reproduce this exact report.
  Map<String, dynamic> get reproducibility => {
        'asOf': artifact.context.asOf.toUtc().toIso8601String(),
        'policyVersion': artifact.context.policyVersion,
        'inputViewIds': artifact.context.inputViewIds,
        'queryHash': artifact.context.queryHash,
      };
}

/// The outcome of [ReportService.reproduce].
class ReproduceResult {
  const ReproduceResult({required this.identical, this.reason, this.content});

  /// The report rendered again from its recorded inputs equals the saved one.
  final bool identical;

  /// Why not: a view is gone or changed, or the content differs.
  final String? reason;
  final String? content;
}

class ReportService {
  /// Told when a report is materialized (the edges to its views and policy).
  final Future<void> Function(Artifact artifact)? onCreated;

  ReportService({
    required ViewStoragePort views,
    required ArtifactStoragePort artifacts,
    ArtifactContentStore? contentStore,
    this.narrator,
    this.onCreated,
    DateTime Function()? clock,
  })  : _views = views,
        _artifacts = artifacts,
        _store = contentStore ?? InMemoryArtifactContentStore(),
        _clock = clock ?? DateTime.now;

  final ViewStoragePort _views;
  final ArtifactStoragePort _artifacts;
  final ArtifactContentStore _store;
  final ReportNarrator? narrator;
  final DateTime Function() _clock;

  static const formats = {'markdown', 'html', 'json', 'csv'};

  /// Build a report of [requestType] (the view type to report on) for
  /// [period], from the current views as of [asOf] (default: now): per view
  /// type and scope, the latest view computed by then that overlaps the
  /// period. Saves an artifact, or returns the existing one built from the same
  /// inputs. Throws [StateError] when no view qualifies.
  Future<ReportResult> materialize({
    required String workspaceId,
    required String requestType,
    required ViewPeriod period,
    String? scope,
    String format = 'markdown',
    DateTime? asOf,
    String policyVersion = '',
    Map<String, dynamic> options = const {},
    ArtifactType type = ArtifactType.report,
    Duration? retention,
    String? title,
  }) async {
    if (!formats.contains(format)) {
      throw ArgumentError('Unsupported format "$format"');
    }
    final at = (asOf ?? _clock()).toUtc();
    final views = await _select(workspaceId, requestType, period, scope, at);
    if (views.isEmpty) {
      throw StateError(
          'No $requestType view for ${period.start.toIso8601String()}..${period.end.toIso8601String()}');
    }
    final heading = title ?? '$requestType report';
    final hash = _hash({
      'requestType': requestType,
      'period': _periodJson(period),
      'scope': scope,
      'format': format,
      'asOf': at.toIso8601String(),
      'policyVersion': policyVersion,
      'options': options,
      'title': heading,
      'views': [for (final v in views) _viewStamp(v)],
    });

    for (final a in await _artifacts
        .queryArtifacts(ArtifactQuery(workspaceId: workspaceId))) {
      if (a.context.queryHash != hash) continue;
      final expires = a.expiresAt;
      if (expires != null && !expires.isAfter(_clock())) continue;
      final saved = await _store.get(a.contentRef);
      if (saved != null) {
        return ReportResult(artifact: a, content: saved, reused: true);
      }
    }

    var content = render(views, format,
        title: heading,
        period: period,
        scope: scope,
        asOf: at,
        policyVersion: policyVersion);
    String? narrative;
    if (narrator != null) {
      narrative = await narrator!(views, options);
      content = _withNarrative(content, format, narrative);
    }
    final id = generateId('art');
    final ref = await _store.put(id, content, format);
    final now = _clock();
    final artifact = Artifact(
      artifactId: id,
      type: type,
      format: format,
      contentRef: ref,
      sizeBytes: utf8.encode(content).length,
      title: heading,
      meta: {
        'requestType': requestType,
        'period': _periodJson(period),
        'scope': scope,
        'generatedAt': now.toUtc().toIso8601String(),
        'sourceViewCount': views.length,
        'inputViews': {
          for (final v in views)
            v.viewId: v.computedAt.toUtc().toIso8601String(),
        },
        'narrated': narrative != null,
      },
      context: GenerationContext(
        asOf: at,
        policyVersion: policyVersion,
        inputViewIds: [for (final v in views) v.viewId],
        params: {
          'requestType': requestType,
          'period': _periodJson(period),
          'scope': scope,
          'format': format,
          'options': options,
        },
        queryHash: hash,
      ),
      workspaceId: workspaceId,
      createdAt: now,
      expiresAt: retention == null ? null : now.add(retention),
    );
    await _artifacts.saveArtifact(artifact);
    await onCreated?.call(artifact);
    return ReportResult(artifact: artifact, content: content, reused: false);
  }

  /// Render the saved report again from the views it was built on and compare.
  /// Not identical when a view is gone, was recomputed since (its computation
  /// time moved), or the content differs. A report written with a narrator is
  /// compared without its narrative, which is not deterministic.
  Future<ReproduceResult> reproduce(String artifactId) async {
    final a = await _artifacts.getArtifact(artifactId);
    if (a == null) throw ArgumentError('Artifact not found: $artifactId');
    final saved = await _store.get(a.contentRef);
    if (saved == null) {
      return const ReproduceResult(identical: false, reason: 'content is gone');
    }
    final stamps =
        Map<String, dynamic>.from((a.meta['inputViews'] as Map?) ?? {});
    final views = <View>[];
    for (final id in a.context.inputViewIds) {
      final v = await _views.getView(id);
      if (v == null) {
        return ReproduceResult(identical: false, reason: 'view $id is gone');
      }
      if (v.computedAt.toUtc().toIso8601String() != stamps[id]) {
        return ReproduceResult(
            identical: false, reason: 'view $id was recomputed');
      }
      views.add(v);
    }
    final params = a.context.params;
    final period = ViewPeriod(
      start: DateTime.parse((params['period'] as Map)['start'] as String),
      end: DateTime.parse((params['period'] as Map)['end'] as String),
    );
    final format = a.format;
    var again = render(views, format,
        title: a.title ?? '',
        period: period,
        scope: params['scope'] as String?,
        asOf: a.context.asOf,
        policyVersion: a.context.policyVersion);
    var expected = saved;
    if (a.meta['narrated'] == true) {
      expected = _withoutNarrative(saved, format);
      again = _withoutNarrative(again, format);
    }
    return ReproduceResult(
      identical: again == expected,
      reason: again == expected ? null : 'content differs',
      content: again,
    );
  }

  /// Delete artifacts of [workspaceId] whose retention has passed, with their
  /// content. Returns how many.
  Future<int> cleanupExpired(String workspaceId) async {
    final now = _clock();
    var n = 0;
    for (final a in await _artifacts
        .queryArtifacts(ArtifactQuery(workspaceId: workspaceId))) {
      final expires = a.expiresAt;
      if (expires == null || expires.isAfter(now)) continue;
      await _store.delete(a.contentRef);
      await _artifacts.deleteArtifact(a.artifactId);
      n++;
    }
    return n;
  }

  // ---- selection ---------------------------------------------------------------------

  Future<List<View>> _select(String workspaceId, String viewType,
      ViewPeriod period, String? scope, DateTime asOf) async {
    final all = await _views.queryViews(
        ViewQuery(workspaceId: workspaceId, viewType: viewType, scope: scope));
    final best = <String, View>{};
    for (final v in all) {
      if (v.computedAt.isAfter(asOf)) continue;
      if (!v.period.start.isBefore(period.end) ||
          !v.period.end.isAfter(period.start)) {
        continue;
      }
      final key = '${v.viewType}|${v.scope}|${v.period.start}|${v.period.end}';
      final current = best[key];
      if (current == null || v.computedAt.isAfter(current.computedAt)) {
        best[key] = v;
      }
    }
    return best.values.toList()
      ..sort((a, b) {
        final byStart = a.period.start.compareTo(b.period.start);
        return byStart != 0 ? byStart : a.viewId.compareTo(b.viewId);
      });
  }

  // ---- rendering ------------------------------------------------------------------------

  /// Render [views] in [format]. Deterministic: the same views and parameters
  /// give the same text. Keys are sorted.
  static String render(
    List<View> views,
    String format, {
    required String title,
    required ViewPeriod period,
    String? scope,
    required DateTime asOf,
    String policyVersion = '',
  }) {
    switch (format) {
      case 'json':
        return const JsonEncoder.withIndent('  ').convert(_canonical({
          'title': title,
          'period': _periodJson(period),
          'scope': scope,
          'asOf': asOf.toUtc().toIso8601String(),
          'policyVersion': policyVersion,
          'views': [
            for (final v in views)
              {
                'viewId': v.viewId,
                'viewType': v.viewType,
                'title': v.title,
                'scope': v.scope,
                'period': _periodJson(v.period),
                'metrics': v.metrics,
                'dimensions': v.dimensions,
              },
          ],
        }));
      case 'csv':
        final rows = <List<String>>[
          ['view', 'section', 'key', 'value'],
          for (final v in views) ...[
            for (final k in _sorted(v.metrics))
              [v.viewId, 'metric', k, _text(v.metrics[k])],
            for (final k in _sorted(v.dimensions))
              [v.viewId, 'dimension', k, _text(v.dimensions[k])],
          ],
        ];
        return '${rows.map((r) => r.map(_csv).join(',')).join('\n')}\n';
      case 'html':
        final b = StringBuffer()
          ..writeln('<h1>${_esc(title)}</h1>')
          ..writeln('<p>Period: ${_esc(_day(period.start))} to '
              '${_esc(_day(period.end))}'
              '${scope == null ? '' : ' · Scope: ${_esc(scope)}'}'
              ' · As of ${_esc(asOf.toUtc().toIso8601String())}</p>');
        for (final v in views) {
          b.writeln('<h2>${_esc(v.title)}</h2>');
          _htmlTable(b, 'Metrics', v.metrics);
          _htmlTable(b, 'Dimensions', v.dimensions);
        }
        return b.toString();
      default:
        final b = StringBuffer()
          ..writeln('# $title')
          ..writeln()
          ..writeln('- Period: ${_day(period.start)} to ${_day(period.end)}')
          ..writeln('- Scope: ${scope ?? 'all'}')
          ..writeln('- As of: ${asOf.toUtc().toIso8601String()}');
        if (policyVersion.isNotEmpty) b.writeln('- Policy: $policyVersion');
        for (final v in views) {
          b
            ..writeln()
            ..writeln('## ${v.title}');
          _mdTable(b, 'Metrics', v.metrics);
          _mdTable(b, 'Dimensions', v.dimensions);
        }
        return b.toString();
    }
  }

  static const _narrativeMark = '<!--narrative-->';

  static String _withNarrative(String content, String format, String text) {
    switch (format) {
      case 'markdown':
        return '$content\n$_narrativeMark\n## Narrative\n\n$text\n';
      case 'html':
        return '$content$_narrativeMark\n<h2>Narrative</h2>\n<p>${_esc(text)}</p>\n';
      case 'json':
        final m = jsonDecode(content) as Map<String, dynamic>;
        m['narrative'] = text;
        return const JsonEncoder.withIndent('  ').convert(m);
      default:
        return content;
    }
  }

  static String _withoutNarrative(String content, String format) {
    if (format == 'json') {
      final m = jsonDecode(content) as Map<String, dynamic>
        ..remove('narrative');
      return const JsonEncoder.withIndent('  ').convert(m);
    }
    final i = content.indexOf(_narrativeMark);
    return (i < 0 ? content : content.substring(0, i)).trimRight();
  }

  static void _mdTable(StringBuffer b, String name, Map<String, dynamic> m) {
    if (m.isEmpty) return;
    b
      ..writeln()
      ..writeln('### $name')
      ..writeln()
      ..writeln('| Name | Value |')
      ..writeln('|---|---|');
    for (final k in _sorted(m)) {
      b.writeln(
          '| ${k.replaceAll('|', r'\|')} | ${_text(m[k]).replaceAll('|', r'\|')} |');
    }
  }

  static void _htmlTable(StringBuffer b, String name, Map<String, dynamic> m) {
    if (m.isEmpty) return;
    b
      ..writeln('<h3>$name</h3>')
      ..writeln('<table>');
    for (final k in _sorted(m)) {
      b.writeln('<tr><td>${_esc(k)}</td><td>${_esc(_text(m[k]))}</td></tr>');
    }
    b.writeln('</table>');
  }

  static List<String> _sorted(Map<String, dynamic> m) =>
      m.keys.toList()..sort();

  static String _text(Object? v) =>
      v is Map || v is List ? jsonEncode(_canonical(v)) : '$v';

  static String _csv(String s) =>
      s.contains(RegExp(r'[",\n]')) ? '"${s.replaceAll('"', '""')}"' : s;

  static String _esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  static String _day(DateTime d) {
    final u = d.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${u.year}-${two(u.month)}-${two(u.day)}';
  }

  static Map<String, dynamic> _periodJson(ViewPeriod p) => {
        'start': p.start.toUtc().toIso8601String(),
        'end': p.end.toUtc().toIso8601String(),
      };

  Map<String, dynamic> _viewStamp(View v) => {
        'id': v.viewId,
        'computedAt': v.computedAt.toUtc().toIso8601String(),
        'metrics': v.metrics,
        'dimensions': v.dimensions,
      };

  /// Maps with sorted keys, recursively, so equal data encodes equally.
  static Object? _canonical(Object? v) {
    if (v is Map) {
      final keys = v.keys.map((k) => '$k').toList()..sort();
      return {for (final k in keys) k: _canonical(v[k])};
    }
    if (v is List) return [for (final e in v) _canonical(e)];
    if (v is DateTime) return v.toUtc().toIso8601String();
    return v;
  }

  static String _hash(Map<String, dynamic> data) =>
      sha256.convert(utf8.encode(jsonEncode(_canonical(data)))).toString();
}
