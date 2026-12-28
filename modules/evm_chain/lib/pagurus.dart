/// The evm-chain module: a native EVM node (revm, incremental SQLite storage;
/// conquest spike 11's node) the page reaches as JSON-RPC over a loopback
/// WebSocket (`endpoints.ws`, the fast path) or HTTP (`endpoints.rpc`).
///
/// Config (`modules.<id>.config` in pagurus.json), all optional:
/// - `port`: a fixed port (default 0, any free port: the page reads it from
///   the manifest);
/// - `world`: a world to open at start, as `evmnode_openWorld` takes it
///   (`name`, `chainId`, `alloc`, `pinTime`, `blockGasLimit`, `history`,
///   `keepBlocks`, `sync`, `trusted`), so the page can use plain `eth_*`
///   methods; without it the page calls `evmnode_openWorld` itself.
library;

import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:pagurus_module/pagurus_module.dart';

import 'src/native.dart';

PagurusModule createPagurusModule() => EvmChainModule();

class EvmChainModule extends PagurusModule {
  bool _running = false;
  void Function(String)? _log;

  /// One JSON-RPC request handled in-process, for Dart code in the shell.
  String request(String body) {
    final c = body.toNativeUtf8();
    try {
      return takeString(evmnodeRequest(c));
    } finally {
      malloc.free(c);
    }
  }

  @override
  Future<ModuleEndpoints> start(ModuleContext context) async {
    final cfg = context.config;
    final json = jsonEncode({
      'port': cfg['port'] ?? 0,
      'dataDir': ensureDir('${context.dataDir}/worlds'),
      'token': context.token,
      'allowedOrigins': [context.pageOrigin],
    });
    final c = json.toNativeUtf8();
    final int port;
    try {
      port = evmnodeStart(c);
    } finally {
      malloc.free(c);
    }
    if (port < 0) throw StateError('evm node did not start: ${takeString(evmnodeLastError())}');
    _running = true;
    _log = context.log;

    Object? world;
    if (cfg['world'] is Map) {
      final r = jsonDecode(request(jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'evmnode_openWorld',
        'params': [cfg['world']],
      }))) as Map<String, Object?>;
      if (r['error'] != null) throw StateError('evmnode_openWorld: ${jsonEncode(r['error'])}');
      world = r['result'];
      context.log('world open: ${jsonEncode(world)}');
    }
    context.log('listening on 127.0.0.1:$port');
    return ModuleEndpoints(
      endpoints: {
        'ws': 'ws://127.0.0.1:$port/ws',
        'rpc': 'http://127.0.0.1:$port/rpc',
      },
      info: {
        'node': 'pagurus-evm-node 0.1.0 (revm 42.0.1)',
        'methodPrefix': 'evmnode_',
        'world': world,
      },
    );
  }

  @override
  Future<void> resume() async {
    if (_running && evmnodeResume() < 0) _log?.call('cannot listen again: ${takeString(evmnodeLastError())}');
  }

  @override
  Future<void> stop() async {
    if (_running) evmnodeStop();
    _running = false;
  }
}
