// Starts the module as the shell would (build hook, FFI, the node's server)
// and checks the loopback rules: the token, the origin, CORS, and a world
// opened from config.
import 'dart:convert';
import 'dart:io';

import 'package:pagurus_evm_chain/pagurus.dart';
import 'package:pagurus_module/pagurus_module.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late EvmChainModule module;
  late ModuleEndpoints ep;
  const token = 'test-token';
  const origin = 'http://127.0.0.1:47000';

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('pagurus-evm-');
    module = EvmChainModule();
    ep = await module.start(ModuleContext(
      id: 'chain',
      config: {
        'world': {'name': 'test', 'chainId': 1337},
      },
      dataDir: tmp.path,
      cacheDir: tmp.path,
      token: token,
      pageOrigin: origin,
      platform: 'linux',
      log: (m) => print('[chain] $m'),
    ));
  });

  tearDownAll(() async {
    await module.stop();
    tmp.deleteSync(recursive: true);
  });

  Future<(int, String, HttpHeaders)> post(Map<String, String> headers) async {
    final client = HttpClient();
    try {
      final req = await client.postUrl(Uri.parse(ep.endpoints['rpc']!));
      headers.forEach(req.headers.set);
      req.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'eth_chainId'}));
      final res = await req.close();
      return (res.statusCode, await res.transform(utf8.decoder).join(), res.headers);
    } finally {
      client.close();
    }
  }

  test('refuses a request without the token', () async {
    expect((await post({})).$1, 401);
  });

  test('refuses a foreign origin even with the token', () async {
    expect((await post({'authorization': 'Bearer $token', 'origin': 'https://evil.example'})).$1, 403);
  });

  test('answers the page with CORS, on the world opened from config', () async {
    final (status, body, headers) = await post({'authorization': 'Bearer $token', 'origin': origin});
    expect(status, 200);
    expect(headers.value('access-control-allow-origin'), origin);
    expect(jsonDecode(body)['result'], '0x539');
  });

  test('WebSocket with the token in the query', () async {
    final ws = await WebSocket.connect('${ep.endpoints['ws']!}?token=$token', headers: {'origin': origin});
    ws.add(jsonEncode({'jsonrpc': '2.0', 'id': 7, 'method': 'eth_blockNumber'}));
    final reply = jsonDecode(await ws.first as String);
    expect(reply['id'], 7);
    expect(reply['result'], '0x0');
    await ws.close();
  });

  test('coming back changes nothing while it listens', () async {
    await module.resume();
    expect((await post({'authorization': 'Bearer $token'})).$1, 200);
  });

  test('in-process request', () {
    expect(jsonDecode(module.request('{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}'))['result'], '0x539');
  });
}
