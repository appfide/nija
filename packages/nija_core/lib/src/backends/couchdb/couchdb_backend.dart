import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:nija_core/src/backend/backend_config.dart';
import 'package:nija_core/src/backend/backend_descriptor.dart';
import 'package:nija_core/src/backend/config_field.dart';
import 'package:nija_core/src/backend/sync_backend.dart';
import 'package:nija_core/src/model/clip_item.dart';
import 'package:nija_core/src/model/device.dart';
import 'package:nija_core/src/util/http_errors.dart';

/// Apache CouchDB / IBM Cloudant adapter over the plain HTTP API.
///
/// One database holds both item docs (`_id = "clip:<uuid>"`) and device docs
/// (`_id = "device:<uuid>"`), discriminated by a `kind` field. Pull uses a
/// Mango `_find` on `updated_at`; realtime uses the `_changes` longpoll feed.
/// Required index is documented in `docs/backends/couchdb.md`.
class CouchDbBackend implements SyncBackend {
  /// Creates an unconnected adapter. [dio] and `adminDio` replace the HTTP
  /// clients in tests.
  CouchDbBackend({
    Dio? dio,
    this._adminDio,
  }) : _injectedDio = dio;

  /// Descriptor shared with the registry.
  static const BackendDescriptor descriptorStatic = BackendDescriptor(
    id: 'couchdb',
    displayName: 'CouchDB / Cloudant',
    description:
        'Self-hosted CouchDB or IBM Cloudant. Uses the HTTP API directly.',
    docsPath: 'docs/backends/couchdb.md',
    supportsRealtime: true,
    supportsBlobs: true,
    startUrl: 'https://couchdb.apache.org/#download',
    startLabel: 'Download CouchDB',
    startSteps: [
      'Install CouchDB 3 on a computer or server your devices can reach (or create an IBM Cloudant instance), and note the admin login.',
      'Enter the server URL and the login Nija should use below, then tap Check database.',
      'Tap Set up automatically: Nija creates the database and its index, and asks for the admin login once if yours may not.',
    ],
    configSchema: <ConfigField>[
      ConfigField(
        key: 'url',
        label: 'Server URL',
        kind: ConfigFieldKind.url,
        placeholder: 'https://couch.example.com:5984',
      ),
      ConfigField(
        key: 'database',
        label: 'Database name',
        kind: ConfigFieldKind.text,
        defaultValue: 'nija',
      ),
      ConfigField(
        key: 'username',
        label: 'Username',
        kind: ConfigFieldKind.text,
      ),
      ConfigField(
        key: 'password',
        label: 'Password',
        kind: ConfigFieldKind.secret,
      ),
    ],
  );

  final Dio? _injectedDio;
  final Dio Function(String user, String password)? _adminDio;
  Dio? _dio;
  late String _db;
  String? _base;
  late String _user;
  StreamController<ClipItem>? _watchCtl;
  bool _watching = false;

  @override
  BackendDescriptor get descriptor => descriptorStatic;

  Dio get _d => _dio ?? (throw BackendException('CouchDB not connected'));

  @override
  Future<void> connect(BackendConfig config) async {
    _db = Uri.encodeComponent(config.stringOr('database', 'nija'));
    _base = config.url('url');
    _user = config.require('username');
    _dio = _injectedDio ?? _client(_user, config.require('password'));
  }

  Dio _client(String user, String password) => newDio(
    baseUrl: _base,
    headers: {
      'Authorization': 'Basic ${base64Encode(utf8.encode('$user:$password'))}',
      'Accept': 'application/json',
    },
  );

  @override
  Future<ConnectionCheck> testConnection() async {
    final sw = Stopwatch()..start();
    try {
      final r = await _d.get<Map<String, dynamic>>('/');
      await _d.get<Map<String, dynamic>>('/_session');
      final v = r.data?['version'] ?? '?';
      return ConnectionCheck.success('CouchDB $v', latency: sw.elapsed);
    } catch (e) {
      return ConnectionCheck.failure(
        toBackendException(e, context: 'CouchDB').message,
      );
    }
  }

  @override
  Future<SchemaCheck> verifySchema() async {
    try {
      final missing = <String>[];
      try {
        await _d.get<Map<String, dynamic>>('/$_db');
      } on DioException catch (e) {
        if (e.response?.statusCode == 404) {
          return _missing(['database $_db']);
        }
        rethrow;
      }
      final idx = await _d.get<Map<String, dynamic>>('/$_db/_index');
      final indexes = (idx.data?['indexes'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>();
      final hasUpdated = indexes.any(
        (i) => jsonEncode(i['def']).contains('updated_at'),
      );
      if (!hasUpdated) missing.add('index on kind+updated_at');
      return missing.isEmpty ? const SchemaCheck.ready() : _missing(missing);
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB');
    }
  }

  SchemaCheck _missing(List<String> missing) => SchemaCheck(
    ok: false,
    missing: missing,
    hint:
        'Set it up automatically, or create the database and index per '
        '${descriptorStatic.docsPath}.',
    canCreate: true,
    adminFields: const [
      ConfigField(
        key: 'username',
        label: 'Admin username',
        kind: ConfigFieldKind.text,
      ),
      ConfigField(
        key: 'password',
        label: 'Admin password',
        kind: ConfigFieldKind.secret,
      ),
    ],
    adminNote:
        'This login may not create databases. Nija uses the admin login once '
        'to create the database and index and to let your login use it, and '
        'does not keep it.',
    consoleUrl: _base == null
        ? null
        : '${_base!.replaceFirst(RegExp(r'/+$'), '')}/_utils/',
    consoleLabel: 'Open Fauxton',
  );

  @override
  Future<void> createSchema({Map<String, String> admin = const {}}) async {
    final name = admin['username']?.trim() ?? '';
    final pw = admin['password'] ?? '';
    final asAdmin = name.isNotEmpty && pw.isNotEmpty;
    final d = asAdmin ? (_adminDio ?? _client)(name, pw) : _d;
    try {
      try {
        await d.put<Object?>('/$_db');
      } on DioException catch (e) {
        // 412: it exists already.
        if (e.response?.statusCode != 412) rethrow;
      }
      await d.post<Object?>(
        '/$_db/_index',
        data: {
          'index': {
            'fields': ['kind', 'updated_at'],
          },
          'name': 'kind-updated_at',
          'type': 'json',
        },
      );
      if (asAdmin && name != _user) {
        // A new database admits only admins; add the login Nija syncs with.
        final r = await d.get<Map<String, dynamic>>('/$_db/_security');
        final sec = Map<String, dynamic>.of(r.data ?? const {});
        final members = Map<String, dynamic>.of(
          (sec['members'] as Map?)?.cast<String, dynamic>() ?? const {},
        );
        final names = [...(members['names'] as List? ?? const [])];
        if (!names.contains(_user)) {
          members['names'] = [...names, _user];
          members['roles'] ??= <String>[];
          sec['members'] = members;
          sec['admins'] ??= {'names': <String>[], 'roles': <String>[]};
          await d.put<Object?>('/$_db/_security', data: sec);
        }
      }
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 401 || status == 403) {
        throw BackendException(
          asAdmin
              ? 'CouchDB refused the admin login.'
              : 'This CouchDB login may not create databases.',
          cause: e,
          isAuth: true,
        );
      }
      throw toBackendException(e, context: 'CouchDB');
    } finally {
      if (asAdmin) d.close();
    }
  }

  @override
  Future<void> upsert(List<ClipItem> items) async {
    if (items.isEmpty) return;
    try {
      final ids = items.map((i) => 'clip:${i.id}').toList();
      final revs = await _fetchRevs(ids);
      final docs = [
        for (final i in items)
          <String, Object?>{
            '_id': 'clip:${i.id}',
            if (revs['clip:${i.id}'] != null) '_rev': revs['clip:${i.id}'],
            'kind': 'clip',
            ...i.toMap(),
          },
      ];
      final r = await _d.post<List<dynamic>>(
        '/$_db/_bulk_docs',
        data: {'docs': docs},
      );
      final conflicts = (r.data ?? const [])
          .cast<Map<String, dynamic>>()
          .where((x) => x['error'] != null)
          .toList();
      if (conflicts.isNotEmpty) {
        throw BackendException(
          'CouchDB rejected ${conflicts.length} doc(s): ${conflicts.first['reason']}',
          isTransient: true,
        );
      }
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB upsert');
    }
  }

  Future<Map<String, String?>> _fetchRevs(List<String> ids) async {
    final r = await _d.post<Map<String, dynamic>>(
      '/$_db/_all_docs',
      data: {'keys': ids},
    );
    final out = <String, String?>{};
    for (final row
        in (r.data?['rows'] as List<dynamic>? ?? const [])
            .cast<Map<String, dynamic>>()) {
      final value = row['value'];
      if (value is Map && value['deleted'] != true) {
        out[row['key'] as String] = value['rev'] as String?;
      }
    }
    return out;
  }

  @override
  Future<List<ClipItem>> pullSince(
    DateTime? cursor, {
    required String excludeDeviceId,
    int limit = 500,
  }) async {
    try {
      final selector = <String, Object?>{
        'kind': 'clip',
        'device_id': {r'$ne': excludeDeviceId},
        'updated_at': {r'$gt': cursor?.toUtc().toIso8601String() ?? ''},
      };
      final r = await _d.post<Map<String, dynamic>>(
        '/$_db/_find',
        data: {
          'selector': selector,
          'sort': [
            {'kind': 'asc'},
            {'updated_at': 'asc'},
          ],
          'limit': limit,
        },
      );
      final docs = (r.data?['docs'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>();
      return docs.map(_toItem).toList();
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB pull');
    }
  }

  @override
  Stream<ClipItem> watch({required String excludeDeviceId}) {
    final ctl = _watchCtl ??= StreamController<ClipItem>.broadcast(
      onListen: () {
        _watching = true;
        unawaited(_longpoll(excludeDeviceId));
      },
      onCancel: () => _watching = false,
    );
    return ctl.stream;
  }

  Future<void> _longpoll(String excludeDeviceId) async {
    var since = 'now';
    while (_watching && _dio != null) {
      try {
        final r = await _d.post<Map<String, dynamic>>(
          '/$_db/_changes',
          queryParameters: {
            'feed': 'longpoll',
            'since': since,
            'include_docs': 'true',
            'filter': '_selector',
            'timeout': '55000',
          },
          data: {
            'selector': {
              'kind': 'clip',
              'device_id': {r'$ne': excludeDeviceId},
            },
          },
          options: Options(receiveTimeout: const Duration(seconds: 70)),
        );
        since = (r.data?['last_seq'] ?? since).toString();
        for (final row
            in (r.data?['results'] as List<dynamic>? ?? const [])
                .cast<Map<String, dynamic>>()) {
          final doc = row['doc'];
          if (doc is Map<String, dynamic>) _watchCtl?.add(_toItem(doc));
        }
      } catch (e) {
        if (!_watching) return;
        _watchCtl?.addError(toBackendException(e, context: 'CouchDB changes'));
        await Future<void>.delayed(const Duration(seconds: 5));
      }
    }
  }

  @override
  Future<void> tombstone(String id, DateTime now) async {
    try {
      final r = await _d.get<Map<String, dynamic>>(
        '/$_db/clip:$id',
        options: Options(validateStatus: (s) => s == 200 || s == 404),
      );
      if (r.statusCode == 404) return;
      final ts = now.toUtc().toIso8601String();
      final doc = Map<String, Object?>.from(r.data!)
        ..['deleted_at'] = ts
        ..['updated_at'] = ts
        ..['content'] = '';
      await _d.put<Map<String, dynamic>>('/$_db/clip:$id', data: doc);
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB tombstone');
    }
  }

  @override
  Future<void> registerDevice(Device device) async {
    try {
      final id = 'device:${device.id}';
      final r = await _d.get<Map<String, dynamic>>(
        '/$_db/$id',
        options: Options(validateStatus: (s) => s == 200 || s == 404),
      );
      if (r.statusCode == 404) {
        await _d.put<Map<String, dynamic>>(
          '/$_db/$id',
          data: {'_id': id, 'kind': 'device', ...device.toMap()},
        );
        return;
      }
      // Merge presence into the existing doc; membership fields untouched.
      final doc = Map<String, Object?>.from(r.data!)
        ..addAll(device.presenceMap());
      await _d.put<Map<String, dynamic>>('/$_db/$id', data: doc);
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB device');
    }
  }

  @override
  Future<void> updateDevice(Device device) async {
    try {
      final id = 'device:${device.id}';
      final revs = await _fetchRevs([id]);
      await _d.put<Map<String, dynamic>>(
        '/$_db/$id',
        data: {
          '_id': id,
          if (revs[id] != null) '_rev': revs[id],
          'kind': 'device',
          ...device.toMap(),
        },
      );
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB device');
    }
  }

  @override
  Future<void> deleteDevice(String id) async {
    try {
      final docId = 'device:$id';
      final revs = await _fetchRevs([docId]);
      final rev = revs[docId];
      if (rev == null) return;
      await _d.delete<Map<String, dynamic>>(
        '/$_db/$docId',
        queryParameters: {'rev': rev},
        options: Options(validateStatus: (s) => s == 200 || s == 404),
      );
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB device');
    }
  }

  @override
  Future<List<Device>> listDevices() async {
    try {
      final r = await _d.post<Map<String, dynamic>>(
        '/$_db/_find',
        data: {
          'selector': {'kind': 'device'},
          'limit': 200,
        },
      );
      final docs = (r.data?['docs'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>();
      return docs
          .map((d) => Device.fromMap(Map<String, Object?>.from(d)))
          .toList();
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB devices');
    }
  }

  @override
  Future<int> purgeBefore(DateTime before) async {
    try {
      final r = await _d.post<Map<String, dynamic>>(
        '/$_db/_find',
        data: {
          'selector': {
            'kind': 'clip',
            'updated_at': {r'$lt': before.toUtc().toIso8601String()},
          },
          'fields': ['_id', '_rev'],
          'limit': 1000,
        },
      );
      final docs = (r.data?['docs'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>();
      if (docs.isEmpty) return 0;
      await _d.post<List<dynamic>>(
        '/$_db/_bulk_docs',
        data: {
          'docs': [
            for (final d in docs)
              {'_id': d['_id'], '_rev': d['_rev'], '_deleted': true},
          ],
        },
      );
      return docs.length;
    } catch (e) {
      throw toBackendException(e, context: 'CouchDB purge');
    }
  }

  @override
  Future<void> dispose() async {
    _watching = false;
    await _watchCtl?.close();
    _watchCtl = null;
    if (_injectedDio == null) _dio?.close(force: true);
    _dio = null;
  }

  static ClipItem _toItem(Map<String, dynamic> doc) =>
      ClipItem.fromMap(Map<String, Object?>.from(doc));
}
