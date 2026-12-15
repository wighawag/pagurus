// The engine: one on-device model at a time through flutter_edge_ai's
// LiteRT-LM engine, generations serialized. Ported from web-ai-exploration's
// Android shell (app/lib/native_model.dart, measured on a Pixel 8a), with the
// model chosen by the page from the catalog instead of a Flutter screen.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

/// What one generation cost, as the OpenAI-compatible endpoint reports it
/// (`usage`, and llama.cpp-style `timings`, which pages read as speeds).
class ChatResult {
  ChatResult({
    required this.text,
    required this.promptTokens,
    required this.completionTokens,
    required this.ms,
    this.decodeTokensPerSecond,
    this.timeToFirstTokenMs,
    this.toolCalls = const [],
    this.truncated = false,
  });

  final String text;

  /// the model's tool calls (name, arguments), when tools were offered
  final List<({String name, Map<String, dynamic> args})> toolCalls;

  /// the reply hit the output cap before it was complete: [text] is what came
  final bool truncated;
  final int promptTokens;
  final int completionTokens;
  final int ms;
  final double? decodeTokensPerSecond;
  final double? timeToFirstTokenMs;

  double? get prefillTokensPerSecond =>
      timeToFirstTokenMs != null && timeToFirstTokenMs! > 0 ? promptTokens / (timeToFirstTokenMs! / 1000) : null;

  Map<String, Object?> toJson() => {
        'ms': ms,
        'promptTokens': promptTokens,
        'completionTokens': completionTokens,
        'decodeTokensPerSecond': decodeTokensPerSecond,
        'prefillTokensPerSecond': prefillTokensPerSecond,
      };
}

PreferredBackend parseBackend(Object? b) => b == 'cpu' ? PreferredBackend.cpu : PreferredBackend.gpu;

/// The file of [model] to run on [backend]: what the catalog says this
/// runtime runs, else a plain build (not an NPU or web bundle).
LiteRtLmVariant? variantOf(LiteRtLmModel model, PreferredBackend backend) {
  final v = model.variantFor(backend: backend);
  if (v != null) return v;
  for (final x in model.variants) {
    if (x.npuTarget == null && !x.isWebBundle) return x;
  }
  return null;
}

/// One model at a time. [state] is what the page polls: `idle`,
/// `downloading` (with [progress]), `loading`, `ready`, `failed` (with [error]).
class Engine {
  Engine({required this.allowed, required this.defaultMaxTokens, required this.log});

  /// catalog ids the page may load (empty: all)
  final Set<String> allowed;
  final int defaultMaxTokens;
  final void Function(String) log;

  String state = 'idle';
  double? progress;
  String? error;
  String? modelId;
  String? backendName;
  ChatResult? last;
  InferenceModel? _loaded;
  Future<void> _queue = Future.value();
  Future<void>? _loading;

  bool get ready => _loaded != null;

  static Future<void> initialize() => FlutterEdgeAi.initialize(inferenceEngines: [LiteRtLmEngine()]);

  Iterable<LiteRtLmModel> get catalog => LiteRtLmModels.all.where((m) => allowed.isEmpty || allowed.contains(m.id));

  LiteRtLmModel? find(String id) {
    for (final m in catalog) {
      if (m.id == id) return m;
    }
    return null;
  }

  Map<String, Object?> status() => {
        'state': state,
        if (progress != null) 'progress': progress,
        if (error != null) 'error': error,
        if (modelId != null) 'model': modelId,
        if (backendName != null) 'backend': backendName,
        if (last != null) 'last': last!.toJson(),
      };

  /// Download [id] (once) and load it; returns at once, the page polls
  /// [status]. A second call while one is in flight waits for it first.
  Future<void> load(String id, {PreferredBackend backend = PreferredBackend.gpu, int? maxTokens, String? hfToken}) {
    final model = find(id);
    if (model == null) throw ArgumentError('unknown or not allowed model "$id"');
    final variant = variantOf(model, backend);
    if (variant == null) throw ArgumentError('no file of "$id" runs here');
    final previous = _loading ?? Future.value();
    final run = previous.then((_) => _load(model, variant, backend, maxTokens ?? defaultMaxTokens, hfToken));
    _loading = run.catchError((_) {});
    return run;
  }

  Future<void> _load(LiteRtLmModel model, LiteRtLmVariant variant, PreferredBackend backend, int maxTokens, String? hfToken) async {
    try {
      await unload();
      modelId = model.id;
      error = null;
      final file = variant.file.path.split('/').last;
      _set('downloading', 0);
      log('installing ${variant.id} ($file, ${(variant.file.sizeBytes / 1e9).toStringAsFixed(2)} GB)');
      await FlutterEdgeAi.installModelFromCatalog(variant, token: hfToken)
          .withProgress((percent) => _set('downloading', percent / 100))
          .install();
      _set('loading');
      _loaded = await FlutterEdgeAi.getActiveModel(
        maxTokens: maxTokens,
        preferredBackend: backend,
        defaults: variant.runtimeDefaults,
      );
      backendName = _loaded!.activeBackend?.name ?? backend.name;
      _set('ready');
      log('ready: ${model.id} on $backendName');
    } catch (e) {
      error = '$e';
      _set('failed');
      log('load failed: $e');
      rethrow;
    }
  }

  Future<void> unload() async {
    final m = _loaded;
    _loaded = null;
    backendName = null;
    if (m != null) await m.close();
    _set('idle');
  }

  void _set(String s, [double? p]) {
    state = s;
    progress = p;
  }

  /// one generation: a system instruction, the turns, and optionally a JSON
  /// schema the reply is held to (LiteRT-LM constrained decoding) or tools
  /// (native tool calling, which LiteRT-LM renders and parses)
  Future<ChatResult> chat({
    required String system,
    required List<ChatTurn> turns,
    Map<String, Object?>? schema,
    List<Tool> tools = const [],
    bool toolRequired = false,
    int? maxTokens,
    double? temperature,
  }) {
    final done = Completer<ChatResult>();
    _queue = _queue.then((_) async {
      try {
        done.complete(
          tools.isNotEmpty
              ? await _chatWithTools(system, turns, tools, toolRequired, maxTokens, temperature)
              : await _chat(system, turns, schema, maxTokens, temperature),
        );
      } catch (error, stack) {
        done.completeError(error, stack);
      }
    });
    return done.future;
  }

  Future<ChatResult> _chatWithTools(
    String system,
    List<ChatTurn> turns,
    List<Tool> tools,
    bool required,
    int? maxTokens,
    double? temperature,
  ) async {
    final loaded = _loaded;
    if (loaded == null) throw StateError('no model loaded: POST /model/load first');
    final started = DateTime.now();
    final chat = await loaded.openChat(
      systemInstruction: system.isEmpty ? null : system,
      tools: tools,
      toolChoice: required ? ToolChoice.required : ToolChoice.auto,
      maxOutputTokens: maxTokens,
      temperature: temperature,
    );
    try {
      for (final turn in turns) {
        await chat.addQuery(turn.message);
      }
      final response = await chat.generateChatResponse();
      SessionMetrics? metrics;
      try {
        metrics = chat.session.getSessionMetrics();
      } catch (_) {
        // no metrics on this engine
      }
      final text = response is TextResponse ? response.token : '';
      final calls = response is FunctionCallResponse
          ? [(name: response.name, args: response.args)]
          : toolCallsInText(text);
      final result = ChatResult(
        text: calls.isNotEmpty && response is TextResponse ? '' : text,
        toolCalls: calls,
        promptTokens: metrics?.inputTokens ?? 0,
        completionTokens: metrics?.outputTokens ?? 0,
        ms: DateTime.now().difference(started).inMilliseconds,
        decodeTokensPerSecond: metrics?.tokensPerSecond,
        timeToFirstTokenMs: metrics?.timeToFirstTokenMs,
      );
      last = result;
      return result;
    } finally {
      await chat.close();
    }
  }

  Future<ChatResult> _chat(
    String system,
    List<ChatTurn> turns,
    Map<String, Object?>? schema,
    int? maxTokens,
    double? temperature,
  ) async {
    final loaded = _loaded;
    if (loaded == null) throw StateError('no model loaded: POST /model/load first');
    final started = DateTime.now();
    final session = await loaded.openSession(
      systemInstruction: system.isEmpty ? null : system,
      maxOutputTokens: maxTokens,
      temperature: temperature,
      responseFormat: schema == null ? null : ResponseFormat.jsonSchema(sanitizeSchema(schema)),
    );
    try {
      for (final turn in turns) {
        await session.addQueryChunk(turn.message);
      }
      String text;
      var truncated = false;
      try {
        text = await session.getResponse();
      } on IncompleteStructuredOutputException catch (error) {
        // the output cap came first (a small model looping on whitespace under
        // the grammar): hand back what came, so the page retries the step
        // instead of failing the whole decision on a 500
        text = error.partialText;
        truncated = true;
      } on NonConformingStructuredOutputException catch (error) {
        text = error.text;
      }
      final metrics = session.getSessionMetrics();
      final result = ChatResult(
        text: text,
        promptTokens: metrics.inputTokens,
        completionTokens: metrics.outputTokens,
        ms: DateTime.now().difference(started).inMilliseconds,
        decodeTokensPerSecond: metrics.tokensPerSecond,
        timeToFirstTokenMs: metrics.timeToFirstTokenMs,
        truncated: truncated,
      );
      last = result;
      return result;
    } finally {
      await session.close();
    }
  }
}

/// One message of the conversation the page sent, as the engine takes it.
class ChatTurn {
  ChatTurn.text(String text, {required bool isUser}) : message = Message(text: text, isUser: isUser);
  ChatTurn.toolCall(String name, Map<String, dynamic> args)
      : message = Message.toolCall(calls: [FunctionCallResponse(name: name, args: args)]);
  ChatTurn.toolResult(String name, Map<String, dynamic> response)
      : message = Message.toolResponse(toolName: name, response: response);

  final Message message;
}

/// A JSON schema cut to the keywords this release enforces
/// (`ResponseFormat.dialect`): `anyOf` becomes its first non-null branch,
/// anything else outside the dialect is dropped. The page validates the reply
/// against the full schema anyway.
Map<String, Object?> sanitizeSchema(Map<String, Object?> schema) {
  final dialect = ResponseFormat.dialect;
  var node = schema;
  final anyOf = node['anyOf'];
  if (anyOf is List && !dialect.contains('anyOf')) {
    final branch = anyOf.whereType<Map>().firstWhere((b) => b['type'] != 'null', orElse: () => {'type': 'string'});
    node = {...Map<String, Object?>.from(branch), if (node['description'] != null) 'description': node['description']};
  }
  final out = <String, Object?>{};
  node.forEach((key, value) {
    if (!dialect.contains(key)) return;
    if (key == 'properties' && value is Map) {
      out[key] = value.map((k, v) => MapEntry(k.toString(), v is Map ? sanitizeSchema(Map<String, Object?>.from(v)) : v));
    } else if ((key == 'items' || key == 'additionalProperties') && value is Map) {
      out[key] = sanitizeSchema(Map<String, Object?>.from(value));
    } else if ((key == 'anyOf' || key == 'oneOf' || key == 'allOf') && value is List) {
      out[key] = value.map((v) => v is Map ? sanitizeSchema(Map<String, Object?>.from(v)) : v).toList();
    } else {
      out[key] = value;
    }
  });
  return out;
}

/// A tool's parameters as Gemma 4's chat template needs them: the
/// [sanitizeSchema] subset, with a `description` on every node (a bare
/// declaration breaks the template, docs/litert-lm.md).
Map<String, Object?> toolSchema(Map<String, Object?> schema, [String name = 'value']) {
  final node = sanitizeSchema(schema);
  final out = <String, Object?>{...node, 'description': node['description'] ?? name.replaceAll('_', ' ')};
  final properties = node['properties'];
  if (properties is Map) {
    out['properties'] = properties.map((k, v) => MapEntry('$k', v is Map ? toolSchema(Map<String, Object?>.from(v), '$k') : v));
  }
  final items = node['items'];
  if (items is Map) out['items'] = toolSchema(Map<String, Object?>.from(items), 'one $name');
  out.remove('additionalProperties');
  return out;
}

/// Gemma 4 under LiteRT-LM, with the tool choice left to it, sometimes writes
/// its tool call as text: an OpenAI-shaped message
/// (`{"role":"assistant","tool_calls":[{"function":{"name":...,"arguments":{...}}}]}`)
/// or a bare `{"name":...,"arguments":...}`, instead of a function call the
/// runtime parses. On the Pixel 8a that was 58 of 60 full-LLM decisions: the
/// page read the whole message as the arguments and fell back. Read such a
/// text back into the calls it means; anything else is no call.
List<({String name, Map<String, dynamic> args})> toolCallsInText(String text) {
  var body = text.trim();
  final fence = RegExp(r'^```(?:json)?\s*([\s\S]*?)\s*```$').firstMatch(body);
  if (fence != null) body = fence.group(1)!.trim();
  if (!body.startsWith('{')) return const [];
  Object? value;
  try {
    value = jsonDecode(body);
  } catch (_) {
    return const [];
  }
  if (value is! Map) return const [];
  final raw = value['tool_calls'] is List ? value['tool_calls'] as List : [value];
  final calls = <({String name, Map<String, dynamic> args})>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final f = item['function'] is Map ? item['function'] as Map : item;
    final name = f['name'];
    var args = f['arguments'] ?? f['parameters'] ?? f['args'];
    if (args is String) {
      try {
        args = jsonDecode(args);
      } catch (_) {
        continue;
      }
    }
    if (name is String && args is Map) calls.add((name: name, args: Map<String, dynamic>.from(args)));
  }
  return calls;
}
