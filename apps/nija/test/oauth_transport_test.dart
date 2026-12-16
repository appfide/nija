// The local web server that takes Supabase's sign-in answer.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nija/features/supabase/oauth_transport.dart';

/// Plays the browser: follows Supabase's redirect to [target].
Future<(int, String)> _visit(Uri target) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(target);
    final res = await req.close();
    return (res.statusCode, await res.transform(utf8.decoder).join());
  } finally {
    client.close();
  }
}

void main() {
  test('takes the answer on localhost and stops listening', () async {
    late (int, String) page;
    final transport = LoopbackTransport(
      open: (url) async {
        expect(url.host, 'api.supabase.com');
        page = await _visit(
          Uri.parse('http://localhost:47823/auth/supabase?code=c1&state=s1'),
        );
        return true;
      },
    );
    expect(transport.redirectUri, 'http://localhost:47823/auth/supabase');

    final answer = await transport.authorize(
      Uri.parse('https://api.supabase.com/v1/oauth/authorize'),
    );
    expect(answer.queryParameters, {'code': 'c1', 'state': 's1'});
    expect(page.$1, HttpStatus.ok);
    expect(page.$2, contains('go back to Nija'));
    // The port is free again once the answer is in.
    final again = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      LoopbackTransport.port,
    );
    await again.close();
  });

  test('cancel ends the wait', () async {
    final transport = LoopbackTransport(open: (_) async => true);
    final waiting = transport.authorize(Uri.parse('https://x.test'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    transport.cancel();
    await expectLater(waiting, throwsA(isA<OAuthCancelled>()));
  });

  test('a browser that cannot open gives an error and frees the '
      'port', () async {
    final transport = LoopbackTransport(open: (_) async => false);
    await expectLater(
      transport.authorize(Uri.parse('https://x.test')),
      throwsA(isA<StateError>()),
    );
    final again = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      LoopbackTransport.port,
    );
    await again.close();
  });
}
