import 'package:flutter_test/flutter_test.dart';
import 'package:pagurus_push/src/address.dart';

void main() {
  const page = 'http://127.0.0.1:31234';
  String? at(String? to, {String? website = 'https://game.example.com'}) => appAddress(to, website: website, pageOrigin: page);

  test('the website is the app', () {
    expect(at('https://game.example.com/room/7/?a=1&b=2#x=%2F'), '$page/room/7/?a=1&b=2#x=%2F');
    expect(at('https://game.example.com'), '$page/');
    expect(at('$page/room'), '$page/room');
    expect(at('/room?a=1'), '$page/room?a=1');
    expect(at('room'), '$page/room');
    expect(at('/room', website: null), '$page/room');
    expect(at('https://GAME.example.com:443/%C3%A9'), '$page/%C3%A9');
  });

  test('anywhere else is nowhere', () {
    for (final to in [
      null, '', 'https://evil.example/', 'http://game.example.com/', 'https://game.example.com:8443/', '//evil.example/x',
      'https://game.example.com@evil.example/', 'https://user@game.example.com/', 'https://game.example.com.evil.example/',
      'javascript:alert(1)', 'data:text/html,x', 'intent://x#Intent;end', 'file:///etc/passwd', 'http:///x', 'http://[', 'http://127.0.0.1:1/',
      r'\\evil.example', r'/\evil.example', '/\tevil', ' https://game.example.com/', 'https://game.example.com/%zz?%zz=1',
      '/__pagurus/manifest.json', '/x/../__pagurus/open', '/${'a' * 5000}', //
    ]) {
      expect(at(to), anyOf(isNull, startsWith('$page/%')), reason: '$to');
    }
    expect(at('https://game.example.com/', website: null), isNull);
  });

  test('a message does not speak for the shell, nor make a path another site', () {
    expect(at('/?pagurus_token=x&a=1&pagurus=android&%70agurus_token=y'), '$page/?a=1');
    expect(at('https://game.example.com//evil.example/x'), '$page/evil.example/x');
  });
}
