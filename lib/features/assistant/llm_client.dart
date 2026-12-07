import 'dart:convert';
import 'package:http/http.dart' as http;
import 'assistant_models.dart';

/// What the assistant needs from a language model: one call that takes the
/// conversation and the available actions, and returns text and/or requests
/// to run actions. Kept small so the provider can be swapped in one file.
abstract class LlmClient {
  Future<Turn> generate(
    List<Turn> history, {
    required String systemPrompt,
    required String model,
    required List<ToolSpec> tools,
  });

  /// Best effort: abandon the call in flight (the Stop button).
  void cancel();
}

/// Gemini refused the call because a quota is used up (HTTP 429).
class QuotaExceeded implements Exception {
  /// A per-day quota; otherwise it frees up after [retryAfter].
  final bool daily;
  final Duration retryAfter;
  const QuotaExceeded({required this.daily, required this.retryAfter});

  /// From the `error` object of Gemini's reply: its details name the quota hit
  /// (quotaId ...PerDay... or ...PerMinute...) and how long to wait (retryDelay).
  factory QuotaExceeded.fromError(Map? error) {
    var daily = false;
    var seconds = 60;
    for (final d in (error?['details'] as List? ?? const [])) {
      for (final v in ((d as Map)['violations'] as List? ?? const [])) {
        if ('${(v as Map)['quotaId']}'.contains('PerDay')) daily = true;
      }
      final delay = double.tryParse('${d['retryDelay']}'.replaceAll('s', ''));
      if (delay != null) seconds = delay.ceil();
    }
    return QuotaExceeded(daily: daily, retryAfter: Duration(seconds: seconds));
  }

  @override
  String toString() => 'Gemini 429: ${daily ? 'daily' : 'short-term'} quota used up';
}

/// Gemini's REST API (generateContent), called straight from the app with the key
/// and model name kept in Firestore (Config/assistant). The key goes in a header,
/// never in the URL, and is scrubbed from any error text, so it cannot reach the
/// chat or the logs.
class GeminiClient implements LlmClient {
  final String apiKey;
  http.Client? _inFlight;
  GeminiClient(this.apiKey);

  static const _types = {
    ParamType.string: 'STRING',
    ParamType.integer: 'INTEGER',
    ParamType.number: 'NUMBER',
    ParamType.boolean: 'BOOLEAN',
    ParamType.stringList: 'ARRAY',
  };

  Map<String, dynamic> _schema(ParamSpec p) => {
        'type': _types[p.type],
        'description': p.description,
        if (p.type == ParamType.stringList) 'items': {'type': 'STRING'},
      };

  /// Our turns as Gemini contents. A model turn is sent back exactly as received
  /// (it carries the model's thought signatures); the results of one round of
  /// actions, and any run of owner messages, go in a single content.
  List<Map<String, dynamic>> _contents(List<Turn> history) {
    final out = <Map<String, dynamic>>[];
    for (final t in history) {
      if (t.role == 'model') {
        final raw = t.raw;
        out.add(raw is Map<String, dynamic>
            ? raw
            : {
                'role': 'model',
                'parts': [
                  if (t.text != null && t.text!.isNotEmpty) {'text': t.text},
                  for (final c in t.calls) {'functionCall': {'name': c.name, 'args': c.args}},
                ],
              });
        continue;
      }
      final part = t.role == 'tool'
          ? {'functionResponse': {'name': t.toolName, 'response': t.result ?? const {}}}
          : {'text': t.text ?? ''};
      if (out.isNotEmpty && out.last['role'] == 'user') {
        (out.last['parts'] as List).add(part);
      } else {
        out.add({'role': 'user', 'parts': [part]});
      }
    }
    return out;
  }

  @override
  Future<Turn> generate(
    List<Turn> history, {
    required String systemPrompt,
    required String model,
    required List<ToolSpec> tools,
  }) async {
    final client = _inFlight = _CancellableClient();
    try {
      Future<http.Response> post() => client.post(
        Uri.https('generativelanguage.googleapis.com', '/v1beta/models/$model:generateContent'),
        headers: {'x-goog-api-key': apiKey, 'content-type': 'application/json'},
        body: jsonEncode({
          'systemInstruction': {'parts': [{'text': systemPrompt}]},
          'contents': _contents(history),
          'tools': [
            {
              'functionDeclarations': [
                for (final t in tools)
                  {
                    'name': t.name,
                    'description': t.description,
                    if (t.params.isNotEmpty)
                      'parameters': {
                        'type': 'OBJECT',
                        'properties': {for (final e in t.params.entries) e.key: _schema(e.value)},
                        if (t.params.values.any((p) => p.required))
                          'required': [for (final e in t.params.entries) if (e.value.required) e.key],
                      },
                  }
              ],
            }
          ],
        }),
      );
      var response = await post();
      // Google's side failing (often "high demand") usually passes: try once more.
      if (response.statusCode == 500 || response.statusCode == 503) {
        await Future.delayed(const Duration(seconds: 1));
        response = await post();
      }
      final body = jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
      if (response.statusCode == 429) throw QuotaExceeded.fromError(body['error'] as Map?);
      if (response.statusCode != 200) {
        final message = (body['error'] as Map?)?['message'] ?? 'no details';
        throw Exception('Gemini ${response.statusCode}: $message'.replaceAll(apiKey, '***'));
      }
      final candidates = body['candidates'] as List? ?? const [];
      final content = candidates.isEmpty
          ? null
          : Map<String, dynamic>.from((candidates.first as Map)['content'] as Map? ?? {});
      final parts = [for (final p in (content?['parts'] as List? ?? const [])) p as Map];
      return Turn.model(
        text: parts.where((p) => p['text'] != null && p['thought'] != true).map((p) => p['text']).join(),
        calls: [
          for (final p in parts)
            if (p['functionCall'] != null)
              ToolCall(p['functionCall']['name'] as String,
                  Map<String, dynamic>.from(p['functionCall']['args'] as Map? ?? {}))
        ],
        raw: content,
      );
    } finally {
      if (identical(_inFlight, client)) _inFlight = null;
    }
  }

  @override
  void cancel() {
    _inFlight?.close();
    _inFlight = null;
  }
}

/// An HTTP client that can be closed to abandon a request in flight.
class _CancellableClient extends http.BaseClient {
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() => _inner.close();
}
