import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:nija_core/nija_core.dart';
import 'package:test/test.dart';

typedef _Request = ({
  String method,
  Uri uri,
  Object? data,
  Map<String, dynamic> headers,
});

/// Answers by `METHOD host/path`; a route may answer differently on each
/// call. Records every request.
class _Server implements HttpClientAdapter {
  _Server(this.routes);
  final Map<String, (int, Object?) Function(_Request r)> routes;
  final List<_Request> seen = [];

  /// Connections to drop before answering.
  int drops = 0;

  List<String> get calls => [
    for (final r in seen) '${r.method} ${r.uri.host}${r.uri.path}',
  ];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final r = (
      method: options.method,
      uri: options.uri,
      data: options.data,
      headers: options.headers,
    );
    seen.add(r);
    if (drops > 0) {
      drops--;
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'dropped',
      );
    }
    final route = routes['${r.method} ${r.uri.host}${r.uri.path}'];
    final (status, body) = route == null
        ? (404, {'message': 'not found'})
        : route(r);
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

Dio _dio(_Server s) =>
    Dio(BaseOptions(baseUrl: 'https://api.supabase.com'))
      ..httpClientAdapter = s;

const _ref = 'abcdefghijklmnopqrst';
const _api = 'api.supabase.com';
const _project = '$_ref.supabase.co';

Map<String, (int, Object?) Function(_Request)> _projectRoutes({
  List<String> statuses = const ['ACTIVE_HEALTHY'],
  int createUser = 200,
  int deleteKey = 200,
}) {
  var i = 0;
  return {
    'GET $_api/v1/projects/$_ref': (_) => (
      200,
      {
        'ref': _ref,
        'name': 'nija',
        'status': statuses[(i++).clamp(0, statuses.length - 1)],
      },
    ),
    'GET $_api/v1/projects/$_ref/health': (_) => (
      200,
      [
        for (final n in ['auth', 'db', 'rest'])
          {'name': n, 'status': 'ACTIVE_HEALTHY'},
      ],
    ),
    'POST $_api/v1/projects/$_ref/database/query': (_) => (201, <Object?>[]),
    'GET $_api/v1/projects/$_ref/api-keys': (_) => (
      200,
      [
        {'id': 's1', 'type': 'secret', 'name': 'default', 'api_key': null},
        {
          'id': 'p1',
          'type': 'publishable',
          'name': 'default',
          'api_key': 'sb_publishable_test',
        },
      ],
    ),
    'POST $_api/v1/projects/$_ref/api-keys': (_) => (
      201,
      {
        'id': '22222222-2222-4222-8222-222222222222',
        'api_key': 'sb_secret_tmp',
      },
    ),
    'DELETE $_api/v1/projects/$_ref/api-keys/22222222-2222-4222-8222-222222222222':
        (_) => (deleteKey, {}),
    'POST $_project/auth/v1/admin/users': (_) => (
      createUser,
      createUser == 200 ? {'id': 'u1'} : {'msg': 'Email address is invalid'},
    ),
    'PATCH $_api/v1/projects/$_ref/config/auth': (_) => (200, {}),
  };
}

void main() {
  group('sign in with Supabase', () {
    test('sends a PKCE challenge and exchanges the code with the '
        'verifier', () async {
      final server = _Server({
        'POST $_api/v1/oauth/token': (_) => (
          201,
          {'access_token': 'at', 'refresh_token': 'rt', 'expires_in': 3600},
        ),
      });
      final oauth = SupabaseOAuth(
        clientId: '66666666-6666-4666-8666-666666666666',
        clientSecret: 'shh',
        redirectUri: 'http://localhost:47823/auth/supabase',
        dio: _dio(server),
      );
      final signIn = oauth.begin();
      final q = signIn.url.queryParameters;
      expect(signIn.url.host, _api);
      expect(signIn.url.path, '/v1/oauth/authorize');
      expect(q['redirect_uri'], 'http://localhost:47823/auth/supabase');
      expect(q['code_challenge_method'], 'S256');
      expect(q['scope'], contains('organizations:read'));
      expect(q['state'], signIn.state);

      final tokens = await oauth.finish(
        signIn,
        Uri.parse(
          'http://localhost:47823/auth/supabase?code=c1&state=${signIn.state}',
        ),
      );
      expect(tokens.accessToken, 'at');
      final form = server.seen.single.data! as Map;
      expect(form['code'], 'c1');
      expect(form['grant_type'], 'authorization_code');
      final challenge = base64Url
          .encode(
            sha256.convert(ascii.encode(form['code_verifier'] as String)).bytes,
          )
          .replaceAll('=', '');
      expect(challenge, q['code_challenge']);
      expect(
        server.seen.single.headers['Authorization'],
        'Basic ${base64Encode(utf8.encode('66666666-6666-4666-8666-666666666666:shh'))}',
      );
    });

    test('refuses an answer for another attempt and a cancelled '
        'sign-in', () async {
      final server = _Server({});
      final oauth = SupabaseOAuth(
        clientId: 'id',
        clientSecret: 's',
        redirectUri: 'http://localhost:47823/auth/supabase',
        dio: _dio(server),
      );
      final signIn = oauth.begin();
      await expectLater(
        oauth.finish(
          signIn,
          Uri.parse('http://localhost:47823/auth/supabase?code=c&state=x'),
        ),
        throwsA(isA<BackendException>()),
      );
      await expectLater(
        oauth.finish(
          signIn,
          Uri.parse('http://localhost:47823/auth/supabase?error=access_denied'),
        ),
        throwsA(
          isA<BackendException>().having(
            (e) => e.message,
            'message',
            contains('cancelled'),
          ),
        ),
      );
      expect(server.seen, isEmpty);
    });
  });

  group('provisioning', () {
    test('waits for the project, creates tables and the sync account, '
        'removes the temporary key and locks sign-ups', () async {
      final server = _Server(
        _projectRoutes(statuses: ['COMING_UP', 'COMING_UP', 'ACTIVE_HEALTHY']),
      );
      final steps = <SupabaseSetupStep>[];
      final p = SupabaseProvisioner(
        SupabaseManagement('at', dio: _dio(server)),
        projectDio: Dio()..httpClientAdapter = server,
        pollInterval: Duration.zero,
      );
      final values = await p.setUp(_ref, lockSignups: true, onStep: steps.add);

      expect(steps, SupabaseSetupStep.values);
      expect(server.calls.where((c) => c.endsWith('/v1/projects/$_ref')), [
        'GET $_api/v1/projects/$_ref',
        'GET $_api/v1/projects/$_ref',
        'GET $_api/v1/projects/$_ref',
      ]);
      expect(values['url'], 'https://$_project');
      expect(values['anon_key'], 'sb_publishable_test');
      expect(values['table'], 'clip_items');
      expect(values['devices_table'], 'devices');
      expect(values['email'], endsWith('@nija.invalid'));
      expect(values['password']!.length, greaterThanOrEqualTo(40));

      final sql =
          (server.seen
                      .firstWhere((r) => r.uri.path.endsWith('/database/query'))
                      .data!
                  as Map)['query']
              as String;
      expect(sql, contains('owner_id = auth.uid()'));
      expect(sql, contains('drop policy if exists "nija anon access"'));

      final create = server.seen.firstWhere(
        (r) => r.uri.path == '/auth/v1/admin/users',
      );
      expect(create.headers['apikey'], 'sb_secret_tmp');
      expect((create.data! as Map)['email_confirm'], isTrue);
      expect(
        server.calls.indexWhere((c) => c.startsWith('DELETE')),
        greaterThan(server.calls.indexWhere((c) => c.contains('admin/users'))),
      );
      final auth = server.seen.last;
      expect(auth.method, 'PATCH');
      expect((auth.data! as Map)['disable_signup'], isTrue);
      expect(p.warnings, isEmpty);
      // The Management token is the only credential sent to the API.
      expect(
        server.seen
            .where((r) => r.uri.host == _api)
            .map((r) => r.headers['Authorization']),
        everyElement('Bearer at'),
      );
    });

    test('leaves sign-ups alone on an existing project', () async {
      final server = _Server(_projectRoutes());
      final p = SupabaseProvisioner(
        SupabaseManagement('at', dio: _dio(server)),
        projectDio: Dio()..httpClientAdapter = server,
      );
      await p.setUp(_ref, lockSignups: false);
      expect(server.calls.where((c) => c.contains('config/auth')), isEmpty);
    });

    test('deletes the temporary key even when the account cannot be '
        'created', () async {
      final server = _Server(_projectRoutes(createUser: 422));
      final p = SupabaseProvisioner(
        SupabaseManagement('at', dio: _dio(server)),
        projectDio: Dio()..httpClientAdapter = server,
      );
      await expectLater(
        p.setUp(_ref, lockSignups: true),
        throwsA(
          isA<BackendException>().having(
            (e) => e.message,
            'message',
            contains('Email address is invalid'),
          ),
        ),
      );
      expect(server.calls.last, startsWith('DELETE'));
    });

    test('a key it cannot delete becomes a warning, not a failure', () async {
      final server = _Server(_projectRoutes(deleteKey: 500));
      final p = SupabaseProvisioner(
        SupabaseManagement('at', dio: _dio(server)),
        projectDio: Dio()..httpClientAdapter = server,
      );
      await p.setUp(_ref, lockSignups: false);
      expect(p.warnings.single, contains('nija_setup_'));
    });

    test('a paused project says so', () async {
      final server = _Server(_projectRoutes(statuses: ['INACTIVE']));
      final p = SupabaseProvisioner(
        SupabaseManagement('at', dio: _dio(server)),
      );
      await expectLater(
        p.waitUntilReady(_ref),
        throwsA(
          isA<BackendException>().having(
            (e) => e.message,
            'message',
            contains('paused'),
          ),
        ),
      );
    });

    test('creates a project in the recommended region', () async {
      final server = _Server({
        'GET $_api/v1/projects/available-regions': (_) => (
          200,
          {
            'recommendations': {
              'smartGroup': {
                'name': 'APAC',
                'code': 'apac',
                'type': 'smartGroup',
              },
              'specific': [
                {'name': 'Mumbai', 'code': 'ap-south-1', 'type': 'specific'},
              ],
            },
          },
        ),
        'POST $_api/v1/projects': (_) =>
            (201, {'ref': _ref, 'name': 'nija', 'status': 'COMING_UP'}),
      });
      final p = SupabaseProvisioner(
        SupabaseManagement('at', dio: _dio(server)),
      );
      final project = await p.createProject(
        const SupabaseOrg(slug: 'org1', name: 'Me'),
      );
      expect(project.ref, _ref);
      final body = server.seen.last.data! as Map;
      expect(body['organization_slug'], 'org1');
      expect(body['region_selection'], {
        'type': 'specific',
        'code': 'ap-south-1',
      });
      expect((body['db_pass'] as String).length, greaterThanOrEqualTo(30));
    });

    test('retries a read when the connection drops, not a write', () async {
      final server = _Server({
        'GET $_api/v1/organizations': (_) => (
          200,
          [
            {'slug': 'org1', 'name': 'Me'},
          ],
        ),
      })..drops = 2;
      final api = SupabaseManagement('at', dio: _dio(server))
        ..retryDelay = Duration.zero;
      expect((await api.organizations()).single.slug, 'org1');
      expect(server.seen, hasLength(3));

      server.drops = 1;
      await expectLater(
        api.updateAuthConfig(_ref, {'disable_signup': true}),
        throwsA(
          isA<BackendException>().having(
            (e) => e.message,
            'message',
            contains('Could not reach Supabase'),
          ),
        ),
      );
      expect(server.seen, hasLength(4));
    });

    test('notices Nija tables already in a project', () async {
      final server = _Server({
        'POST $_api/v1/projects/$_ref/database/query': (_) => (
          201,
          [
            {'present': true},
          ],
        ),
      });
      final p = SupabaseProvisioner(
        SupabaseManagement('at', dio: _dio(server)),
      );
      expect(await p.hasNijaTables(_ref), isTrue);
    });
  });
}
