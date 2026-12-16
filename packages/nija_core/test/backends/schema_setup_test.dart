import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:nija_core/nija_core.dart';
import 'package:test/test.dart';

/// Answers by `METHOD /path` and records every request.
class _Server implements HttpClientAdapter {
  _Server(this.routes);
  final Map<String, (int, Object?)> routes;
  final List<(String, String, Object?, String?)> seen = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    seen.add((
      options.method,
      options.uri.path,
      options.data,
      options.headers['Authorization'] as String?,
    ));
    final (status, body) = routes[key] ?? (404, {'error': 'not_found'});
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

String _basic(String user, String pw) =>
    'Basic ${base64Encode(utf8.encode('$user:$pw'))}';

const _couch = BackendConfig(
  backendId: 'couchdb',
  values: {
    'url': 'https://couch.example',
    'username': 'alice',
    'password': 'alice-pw',
  },
);

void main() {
  group('CouchDB setup', () {
    test('creates the database and index with the saved login', () async {
      final server = _Server({
        'GET /nija': (404, {'error': 'not_found'}),
        'PUT /nija': (201, {'ok': true}),
        'POST /nija/_index': (200, {'result': 'created'}),
      });
      final b = CouchDbBackend(
        dio: Dio(BaseOptions(baseUrl: 'https://couch.example'))
          ..httpClientAdapter = server,
      );
      await b.connect(_couch);
      final check = await b.verifySchema();
      expect(check.ok, isFalse);
      expect(check.canCreate, isTrue);
      expect(check.consoleUrl, 'https://couch.example/_utils/');
      await b.createSchema();
      expect(server.seen.map((r) => '${r.$1} ${r.$2}'), [
        'GET /nija',
        'PUT /nija',
        'POST /nija/_index',
      ]);
      final index = server.seen.last.$3! as Map;
      expect((index['index'] as Map)['fields'], ['kind', 'updated_at']);
    });

    test('asks for the admin when the login may not, then admits the login '
        'to the new database', () async {
      final user = _Server({
        'PUT /nija': (401, {'error': 'unauthorized'}),
      });
      final admin = _Server({
        'PUT /nija': (412, {'error': 'file_exists'}),
        'POST /nija/_index': (200, {'result': 'exists'}),
        'GET /nija/_security': (200, <String, Object?>{}),
        'PUT /nija/_security': (200, {'ok': true}),
      });
      final b = CouchDbBackend(
        dio: Dio(BaseOptions(baseUrl: 'https://couch.example'))
          ..httpClientAdapter = user,
        adminDio: (u, p) => Dio(
          BaseOptions(
            baseUrl: 'https://couch.example',
            headers: {'Authorization': _basic(u, p)},
          ),
        )..httpClientAdapter = admin,
      );
      await b.connect(_couch);
      await expectLater(
        b.createSchema(),
        throwsA(
          isA<BackendException>().having((e) => e.isAuth, 'isAuth', true),
        ),
      );
      await b.createSchema(admin: {'username': 'root', 'password': 'root-pw'});
      expect(
        admin.seen.every((r) => r.$4 == _basic('root', 'root-pw')),
        isTrue,
      );
      final sec = admin.seen.last.$3! as Map;
      expect((sec['members'] as Map)['names'], ['alice']);
    });

    test('a refused admin login is reported as such', () async {
      final b = CouchDbBackend(
        dio: Dio()..httpClientAdapter = _Server({}),
        adminDio: (_, _) => Dio()
          ..httpClientAdapter = _Server({
            'PUT /nija': (401, {'error': 'unauthorized'}),
          }),
      );
      await b.connect(_couch);
      await expectLater(
        b.createSchema(admin: {'username': 'root', 'password': 'nope'}),
        throwsA(
          isA<BackendException>()
              .having((e) => e.isAuth, 'isAuth', true)
              .having((e) => e.message, 'message', contains('admin')),
        ),
      );
    });
  });

  group('Supabase setup', () {
    test('needs a personal access token, asked once', () async {
      final b = SupabaseBackend();
      await b.connect(
        const BackendConfig(
          backendId: 'supabase',
          values: {
            'url': 'https://abcdefghijklmnopqrst.supabase.co',
            'anon_key': 'sb_publishable_x',
          },
        ),
      );
      await expectLater(
        b.createSchema(),
        throwsA(
          isA<BackendException>().having((e) => e.isAuth, 'isAuth', true),
        ),
      );
      await b.dispose();
    });

    test('the SQL editor link carries the whole script', () {
      final sql = SupabaseBackend.setupSql(
        items: 'clip_items',
        devices: 'devices',
        signedIn: false,
      );
      final url = Uri.parse(
        SupabaseBackend.sqlEditorUrl('abcdefghijklmnopqrst', sql),
      );
      expect(url.path, '/dashboard/project/abcdefghijklmnopqrst/sql/new');
      expect(url.queryParameters['content'], sql);
      // Spaces as %20, not +, as the dashboard's own links encode them.
      expect(url.query, isNot(contains('+')));
      expect(SupabaseBackend.sqlEditorUrl(null, sql), contains('/project/_/'));
    });
  });

  test('Firestore rules match where the adapter keeps documents', () {
    // Everything lives under users/{uid}; rules for top-level collections
    // would deny every request.
    expect(
      FirestoreBackend.rules,
      contains('match /users/{uid}/{document=**}'),
    );
    expect(FirestoreBackend.rules, contains('request.auth.uid == uid'));
  });

  test('every database says how to get started', () {
    for (final d in BackendRegistry.builtIn().descriptors) {
      if (d.id == MemoryBackend.descriptorStatic.id) continue;
      expect(d.startSteps, isNotEmpty, reason: d.id);
      expect(d.startUrl, startsWith('https://'), reason: d.id);
      expect(d.startLabel, isNotNull, reason: d.id);
    }
  });
}
