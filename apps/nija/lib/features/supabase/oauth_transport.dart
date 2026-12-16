import 'dart:async';
import 'dart:io';

import 'package:nija/core/platform_info.dart';
import 'package:url_launcher/url_launcher.dart';

/// Build-time settings for Sign in with Supabase, from
/// `--dart-define-from-file=supabase_oauth.env`. Builds without them (forks,
/// local builds) offer only the manual setup.
abstract final class SupabaseOAuthConfig {
  /// OAuth app id.
  static const String clientId = String.fromEnvironment(
    'SUPABASE_OAUTH_CLIENT_ID',
  );

  /// OAuth app secret. Shipped in the app like every native OAuth client's;
  /// PKCE protects the exchange.
  static const String clientSecret = String.fromEnvironment(
    'SUPABASE_OAUTH_CLIENT_SECRET',
  );

  /// Whether this build can sign in with Supabase.
  static bool get available => clientId.isNotEmpty;
}

/// Opens a sign-in page in the browser and waits for its answer.
abstract class OAuthTransport {
  /// The transport for this platform. Supabase accepts only web redirect
  /// addresses, so every platform takes the answer on a local web server.
  factory OAuthTransport.forPlatform() => LoopbackTransport();

  /// Where the provider must send the answer.
  String get redirectUri;

  /// Opens [url] and completes with the URL the provider redirected to.
  Future<Uri> authorize(Uri url);

  /// Stops waiting; [authorize] then fails with [OAuthCancelled].
  void cancel();
}

/// The user stopped the sign-in.
class OAuthCancelled implements Exception {
  @override
  String toString() => 'Sign-in cancelled.';
}

/// Opens [url] for the user to sign in; false when nothing could open it.
typedef BrowserOpener = Future<bool> Function(Uri url);

/// Answer to `http://localhost:47823/auth/supabase`, served once while the
/// sign-in is open. On phones the page opens in a browser sheet over Nija,
/// so the app keeps running and the server stays up.
class LoopbackTransport implements OAuthTransport {
  /// Creates the transport; [open] replaces the browser in tests.
  LoopbackTransport({BrowserOpener? open}) : _open = open ?? _openBrowser;

  /// Port registered with the OAuth app.
  static const int port = 47823;

  final BrowserOpener _open;
  final List<HttpServer> _servers = [];
  Completer<Uri>? _waiting;

  @override
  String get redirectUri => 'http://localhost:$port/auth/supabase';

  @override
  Future<Uri> authorize(Uri url) async {
    final waiting = _waiting = Completer<Uri>();
    // Browsers may resolve localhost to either loopback address.
    for (final address in [
      InternetAddress.loopbackIPv4,
      InternetAddress.loopbackIPv6,
    ]) {
      try {
        _servers.add(await HttpServer.bind(address, port));
      } on SocketException {
        // No IPv6 here, or the port is taken on one address only.
      }
    }
    if (_servers.isEmpty) {
      _waiting = null;
      throw StateError(
        'Port $port is in use, so the sign-in cannot return to Nija. Close '
        'the program using it and try again.',
      );
    }
    for (final server in _servers) {
      server.listen((req) async {
        final ok = req.uri.path == '/auth/supabase';
        req.response
          ..statusCode = ok ? HttpStatus.ok : HttpStatus.notFound
          ..headers.contentType = ContentType.html;
        req.response.write(ok ? _signedInPage : 'Not found');
        await req.response.close();
        if (ok && !waiting.isCompleted) {
          waiting.complete(
            Uri.parse(redirectUri).replace(query: req.uri.query),
          );
        }
      });
    }
    try {
      if (!await _open(url)) throw StateError('Could not open the browser.');
      return await waiting.future;
    } finally {
      _waiting = null;
      await _closeServers();
      if (PlatformInfo.isMobile) {
        try {
          await closeInAppWebView();
        } catch (_) {
          // Already closed by the user, or not supported here.
        }
      }
    }
  }

  @override
  void cancel() {
    final w = _waiting;
    if (w != null && !w.isCompleted) w.completeError(OAuthCancelled());
    unawaited(_closeServers());
  }

  Future<void> _closeServers() async {
    final servers = [..._servers];
    _servers.clear();
    for (final s in servers) {
      await s.close(force: true);
    }
  }
}

// A browser sheet keeps the user in Nija on phones; on desktop the default
// browser, where they are likely signed in to Supabase already.
Future<bool> _openBrowser(Uri url) => launchUrl(
  url,
  mode: PlatformInfo.isMobile
      ? LaunchMode.inAppBrowserView
      : LaunchMode.externalApplication,
);

const String _signedInPage = '''
<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width">
<title>Nija</title>
<body style="font: 16px system-ui; margin: 3em">
<h2>Signed in</h2>
<p>You can close this page and go back to Nija.</p>
''';
