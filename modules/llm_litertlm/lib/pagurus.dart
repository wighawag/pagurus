/// The llm-litertlm module: an on-device LLM (LiteRT-LM through
/// flutter_edge_ai) as an OpenAI-compatible endpoint on loopback.
///
/// The page drives the model, since it is the UI:
/// - `GET  <admin>/models`: the catalog the page may load (id, name, file
///   size, installed);
/// - `POST <admin>/load {"model": "<catalog id>", "backend": "gpu"|"cpu", "maxTokens": 8192, "hfToken": "hf_..."}`:
///   download once, then load, in the background (202); `hfToken` only for
///   models gated on Hugging Face (Gemma 3), never stored by the module;
/// - `GET  <admin>/status`: `{state: idle|downloading|loading|ready|failed, progress, model, backend, error, last}`;
/// - `POST <admin>/unload`;
/// - `GET  <openai>/models`, `POST <openai>/chat/completions`: the OpenAI
///   shape (`response_format: json_schema` through constrained decoding,
///   `tools` through native tool calling, `usage`, llama.cpp `timings`),
///   no streaming yet.
///
/// Every request needs the page's token (`authorization: Bearer`), which an
/// OpenAI client sends as its API key. Starting the module only binds its
/// port: a model loads when the page asks (or `config.autoload`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' show FlutterEdgeAi, PreferredBackend, Tool;
import 'package:pagurus_module/pagurus_module.dart';

import 'src/engine.dart';

PagurusModule createPagurusModule() => LlmModule();

class LlmModule extends PagurusModule {
  HttpServer? _server;
  late Engine _engine;
  late LoopbackGuard _guard;

  @override
  Future<ModuleEndpoints> start(ModuleContext context) async {
    final cfg = context.config;
    await Engine.initialize();
    _engine = Engine(
      allowed: ((cfg['models'] as List?) ?? const []).cast<String>().toSet(),
      defaultMaxTokens: (cfg['maxTokens'] as num?)?.toInt() ?? 8192,
      log: context.log,
    );
    _guard = LoopbackGuard(token: context.token, pageOrigin: context.pageOrigin);
    final server = await bindLoopback(port: (cfg['port'] as num?)?.toInt() ?? 0);
    _server = server;
    server.listen((req) async {
      try {
        if (!await _guard.admit(req)) return;
        await _handle(req);
      } catch (e) {
        try {
          _json(req.response, e is ArgumentError ? 400 : 500, {'error': {'message': '$e'}});
        } catch (_) {}
      }
    });
    final auto = cfg['autoload'];
    if (auto is Map && auto['model'] is String) {
      unawaited(_engine
          .load(auto['model'] as String, backend: parseBackend(auto['backend']), maxTokens: (auto['maxTokens'] as num?)?.toInt())
          .catchError((_) {}));
    }
    final base = 'http://127.0.0.1:${server.port}';
    context.log('listening on 127.0.0.1:${server.port}');
    return ModuleEndpoints(
      endpoints: {'openai': '$base/v1', 'admin': '$base/model'},
      info: {'engine': 'LiteRT-LM (flutter_edge_ai_litertlm 1.21)', 'streaming': false},
    );
  }

  @override
  Future<void> stop() async {
    await _server?.close(force: true);
    try {
      await _engine.unload();
    } catch (_) {}
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final post = req.method == 'POST';
    switch (path) {
      case '/model/models' || '/v1/models':
        final installed = (await FlutterEdgeAi.listInstalledModels()).toSet();
        final models = [
          for (final m in _engine.catalog)
            if (variantOf(m, PreferredBackend.gpu) case final v?)
              {
                'id': m.id,
                'object': 'model',
                'owned_by': 'device',
                'name': m.displayName,
                'license': m.license,
                'sizeBytes': v.file.sizeBytes,
                'installed': installed.contains(v.file.path.split('/').last) || installed.contains(v.id),
                'loaded': _engine.ready && _engine.modelId == m.id,
              },
        ];
        return _json(req.response, 200, path == '/v1/models' ? {'object': 'list', 'data': models.where((m) => m['loaded'] == true).toList()} : {'models': models});
      case '/model/status':
        return _json(req.response, 200, _engine.status());
      case '/model/load' when post:
        final body = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
        final id = body['model'];
        if (id is! String) throw ArgumentError('"model" (a catalog id) is required');
        // validate now (400 for an unknown id), run in the background
        unawaited(_engine
            .load(id,
                backend: parseBackend(body['backend']),
                maxTokens: (body['maxTokens'] as num?)?.toInt(),
                hfToken: body['hfToken'] as String?)
            .catchError((_) {}));
        await Future<void>.delayed(Duration.zero);
        return _json(req.response, 202, _engine.status());
      case '/model/unload' when post:
        await _engine.unload();
        return _json(req.response, 200, _engine.status());
      case '/v1/chat/completions' when post:
        return _chat(req);
    }
    _json(req.response, 404, {'error': {'message': 'no ${req.method} $path'}});
  }

  Future<void> _chat(HttpRequest request) async {
    final body = jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
    if (body['stream'] == true) throw ArgumentError('stream: true is not supported yet');
    if (!_engine.ready) {
      return _json(request.response, 409, {
        'error': {'message': 'no model loaded (state ${_engine.state}): POST /model/load first', 'type': 'model_not_loaded'},
      });
    }
    final tools = ((body['tools'] as List?) ?? const [])
        .whereType<Map>()
        .map((t) => t['function'] as Map? ?? t)
        .map<Tool>((f) => Tool(
              name: '${f['name']}',
              description: '${f['description'] ?? ''}',
              parameters: toolSchema(Map<String, Object?>.from((f['parameters'] as Map?) ?? const {}), '${f['name']}'),
            ))
        .toList();
    final toolChoice = body['tool_choice'];
    final messages = (body['messages'] as List).cast<Map<String, dynamic>>();
    final system = messages.where((m) => m['role'] == 'system').map((m) => _text(m['content'])).join('\n\n');
    final turns = messages.where((m) => m['role'] != 'system').map(_turn).toList();
    final format = body['response_format'] as Map<String, dynamic>?;
    final Map? schema = format?['type'] == 'json_schema' ? ((format?['json_schema'] as Map?)?['schema'] as Map?) : null;
    final result = await _engine.chat(
      system: system,
      turns: turns,
      tools: tools,
      toolRequired: toolChoice is Map || toolChoice == 'required',
      schema: schema == null ? null : Map<String, Object?>.from(schema),
      maxTokens: (body['max_tokens'] as num?)?.toInt(),
      temperature: (body['temperature'] as num?)?.toDouble(),
    );
    _json(request.response, 200, {
      'id': 'pagurus-${DateTime.now().microsecondsSinceEpoch}',
      'object': 'chat.completion',
      'model': _engine.modelId,
      'choices': [
        {
          'index': 0,
          'message': {
            'role': 'assistant',
            'content': result.text,
            if (result.toolCalls.isNotEmpty)
              'tool_calls': [
                for (final (index, call) in result.toolCalls.indexed)
                  {
                    'id': 'call_$index',
                    'type': 'function',
                    'function': {'name': call.name, 'arguments': jsonEncode(call.args)},
                  },
              ],
          },
          'finish_reason': result.toolCalls.isNotEmpty ? 'tool_calls' : (result.truncated ? 'length' : 'stop'),
        },
      ],
      'usage': {
        'prompt_tokens': result.promptTokens,
        'completion_tokens': result.completionTokens,
        'total_tokens': result.promptTokens + result.completionTokens,
      },
      'timings': {
        if (result.decodeTokensPerSecond != null) 'predicted_per_second': result.decodeTokensPerSecond,
        if (result.prefillTokensPerSecond != null) 'prompt_per_second': result.prefillTokensPerSecond,
        'total_ms': result.ms,
      },
    });
  }

  ChatTurn _turn(Map<String, dynamic> m) {
    final role = m['role'] as String?;
    if (role == 'tool') {
      final content = _text(m['content']);
      Object? decoded;
      try {
        decoded = jsonDecode(content);
      } catch (_) {
        decoded = content;
      }
      return ChatTurn.toolResult('${m['name']}', decoded is Map ? Map<String, dynamic>.from(decoded) : {'result': decoded});
    }
    final calls = (m['tool_calls'] as List?)?.whereType<Map>().toList() ?? const [];
    if (role == 'assistant' && calls.isNotEmpty) {
      final function = calls.first['function'] as Map;
      final args = function['arguments'];
      final parsed = args is String ? jsonDecode(args.isEmpty ? '{}' : args) : args;
      return ChatTurn.toolCall('${function['name']}', Map<String, dynamic>.from(parsed as Map));
    }
    return ChatTurn.text(_text(m['content']), isUser: role != 'assistant');
  }

  String _text(Object? content) {
    if (content is String) return content;
    if (content is List) return content.whereType<Map>().map((p) => p['text'] ?? '').join();
    return '';
  }

  Future<void> _json(HttpResponse response, int status, Object value) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(value));
    await response.close();
  }
}
