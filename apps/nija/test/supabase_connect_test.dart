// Sign in with Supabase from the database page: the browser answer comes
// back, the user picks "new project", the app sets it up through the
// Management API, gives the access back and saves a signed-in config.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nija/app/router.dart';
import 'package:nija/data/local/database.dart';
import 'package:nija/data/settings/app_settings.dart';
import 'package:nija/features/supabase/oauth_transport.dart';
import 'package:nija/features/supabase/supabase_connect_page.dart';
import 'package:nija/features/sync/sync_controller.dart';
import 'package:nija/providers.dart';
import 'package:nija/ui/app_theme.dart';
import 'package:nija_core/nija_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _ref = 'abcdefghijklmnopqrst';

/// Answers the browser at once, as if the user approved Nija.
class _Approve implements OAuthTransport {
  @override
  String get redirectUri => 'http://localhost:47823/auth/supabase';

  @override
  Future<Uri> authorize(Uri url) async => Uri.parse(
    'http://localhost:47823/auth/supabase?code=c1&state=${url.queryParameters['state']}',
  );

  @override
  void cancel() {}
}

/// Supabase's Management API and the new project's auth API.
class _Supabase implements HttpClientAdapter {
  final List<String> calls = [];

  (int, Object?) _answer(String key) => switch (key) {
    'POST api.supabase.com/v1/oauth/token' => (
      201,
      {'access_token': 'at', 'refresh_token': 'rt', 'expires_in': 3600},
    ),
    'POST api.supabase.com/v1/oauth/revoke' => (200, {}),
    'GET api.supabase.com/v1/organizations' => (
      200,
      [
        {'id': 'org1', 'slug': 'org1', 'name': 'Me'},
      ],
    ),
    'GET api.supabase.com/v1/projects' => (
      200,
      [
        {'ref': 'zzzzzzzzzzzzzzzzzzzz', 'name': 'blog', 'status': 'INACTIVE'},
      ],
    ),
    'GET api.supabase.com/v1/projects/available-regions' => (200, {}),
    'POST api.supabase.com/v1/projects' => (
      201,
      {'ref': _ref, 'name': 'nija', 'status': 'COMING_UP'},
    ),
    'GET api.supabase.com/v1/projects/$_ref' => (
      200,
      {'ref': _ref, 'name': 'nija', 'status': 'ACTIVE_HEALTHY'},
    ),
    'GET api.supabase.com/v1/projects/$_ref/health' => (
      200,
      [
        {'name': 'db', 'status': 'ACTIVE_HEALTHY'},
      ],
    ),
    'POST api.supabase.com/v1/projects/$_ref/database/query' => (201, []),
    'GET api.supabase.com/v1/projects/$_ref/api-keys' => (
      200,
      [
        {'id': 'p', 'type': 'publishable', 'name': 'd', 'api_key': 'sb_pub'},
      ],
    ),
    'POST api.supabase.com/v1/projects/$_ref/api-keys' => (
      201,
      {'id': '22222222-2222-4222-8222-222222222222', 'api_key': 'sb_tmp'},
    ),
    'DELETE api.supabase.com/v1/projects/$_ref/api-keys/22222222-2222-4222-8222-222222222222' =>
      (200, {}),
    'POST $_ref.supabase.co/auth/v1/admin/users' => (200, {'id': 'u'}),
    'PATCH api.supabase.com/v1/projects/$_ref/config/auth' => (200, {}),
    _ => (404, {'message': 'no route $key'}),
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final key = '${options.method} ${options.uri.host}${options.uri.path}';
    calls.add(key);
    final (status, body) = _answer(key);
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Stands in for the Supabase backend once set up.
class _SetUpSupabase extends MemoryBackend {
  _SetUpSupabase(this.connected);
  final List<BackendConfig> connected;

  @override
  BackendDescriptor get descriptor => SupabaseBackend.descriptorStatic;

  @override
  Future<void> connect(BackendConfig config) async {
    connected.add(config);
    await super.connect(config);
  }
}

void main() {
  testWidgets('sign in, create a project, set it up and save', (tester) async {
    tester.view
      ..physicalSize = const Size(1000, 2400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Supabase();
    final connected = <BackendConfig>[];
    final container = (await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final registry = BackendRegistry.builtIn()
        ..register(
          SupabaseBackend.descriptorStatic,
          () => _SetUpSupabase(connected),
        );
      final db = AppDatabase.withExecutor(NativeDatabase.memory());
      addTearDown(db.close);
      const seed = AppSettings(
        deviceId: 'me',
        deviceName: 'Me',
        onboarded: true,
        backendId: 'supabase',
      );
      final c = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          databaseProvider.overrideWithValue(db),
          backendRegistryProvider.overrideWithValue(registry),
          settingsProvider.overrideWith(() => SeededSettings(seed)),
          supabaseOAuthClientProvider.overrideWithValue((
            '66666666-6666-4666-8666-666666666666',
            'shh',
          )),
          oauthTransportProvider.overrideWithValue(_Approve.new),
          supabaseDioProvider.overrideWithValue(
            () =>
                Dio(BaseOptions(baseUrl: 'https://api.supabase.com'))
                  ..httpClientAdapter = server,
          ),
        ],
      );
      await c.read(settingsRepositoryProvider).save(seed);
      return c;
    }))!;

    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          theme: AppTheme.light(),
          routerConfig: buildAppRouter(
            onboarded: true,
            initialLocation: '/settings/backend',
          ),
        ),
      ),
    );
    await settle();

    expect(find.byKey(const ValueKey('supabase-sign-in-card')), findsOne);
    expect(find.text('Or connect a project yourself'), findsOne);
    await tester.tap(find.byKey(const ValueKey('supabase-sign-in')));
    await settle();

    // Signed in: a new project is offered first, the user's projects after.
    expect(find.byKey(const ValueKey('sb-new-org1')), findsOne);
    expect(
      find.byKey(const ValueKey('sb-project-zzzzzzzzzzzzzzzzzzzz')),
      findsOne,
    );
    expect(find.text('paused'), findsOne);
    await tester.tap(find.byKey(const ValueKey('sb-continue')));
    final sync = container.read(syncControllerProvider.notifier);
    for (var i = 0; i < 200 && sync.adminFingerprint == null; i++) {
      await settle();
    }
    await settle();

    final s = container.read(settingsProvider);
    expect(s.backendId, 'supabase');
    expect(s.backendValues['url'], 'https://$_ref.supabase.co');
    expect(s.backendValues['anon_key'], 'sb_pub');
    expect(s.backendValues['email'], endsWith('@nija.invalid'));
    expect(s.backendValues['password'], isNotEmpty);
    expect(s.backendValues['table'], 'clip_items');
    expect(connected.last.values['email'], s.backendValues['email']);
    // The setup ran in order and the grant was given back at the end.
    expect(
      server.calls,
      containsAllInOrder(<String>[
        'POST api.supabase.com/v1/oauth/token',
        'POST api.supabase.com/v1/projects',
        'POST api.supabase.com/v1/projects/$_ref/database/query',
        'POST $_ref.supabase.co/auth/v1/admin/users',
        'PATCH api.supabase.com/v1/projects/$_ref/config/auth',
        'POST api.supabase.com/v1/oauth/revoke',
      ]),
    );
    expect(sync.adminFingerprint, isNotNull);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      container.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pump(const Duration(minutes: 5));
  });
}
