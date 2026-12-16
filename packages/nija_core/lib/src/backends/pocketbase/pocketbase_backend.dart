import 'dart:async';

import 'package:nija_core/src/backend/backend_config.dart';
import 'package:nija_core/src/backend/backend_descriptor.dart';
import 'package:nija_core/src/backend/config_field.dart';
import 'package:nija_core/src/backend/sync_backend.dart';
import 'package:nija_core/src/model/clip_item.dart';
import 'package:nija_core/src/model/device.dart';
import 'package:nija_core/src/util/redact.dart';
import 'package:pocketbase/pocketbase.dart';

/// PocketBase adapter (self-hosted single binary, SSE realtime).
///
/// PocketBase generates its own 15-char record ids, so our UUID lives in a
/// `clip_id` field with a unique index; upsert = lookup by `clip_id` then
/// create or update. Schema import JSON in `docs/backends/pocketbase.md`.
class PocketBaseBackend implements SyncBackend {
  /// Creates an unconnected adapter.
  PocketBaseBackend();

  /// Descriptor shared with the registry.
  static const BackendDescriptor descriptorStatic = BackendDescriptor(
    id: 'pocketbase',
    displayName: 'PocketBase',
    description:
        'Self-hosted single-binary backend with realtime. Runs anywhere.',
    docsPath: 'docs/backends/pocketbase.md',
    supportsRealtime: true,
    supportsBlobs: true,
    startUrl: 'https://pocketbase.io/docs/',
    startLabel: 'Download PocketBase',
    startSteps: [
      'Download PocketBase and run ./pocketbase serve on a computer or server your devices can reach.',
      'Open its admin page (your URL followed by /_/), create the superuser, then add a record to users for Nija.',
      'Enter the server URL and that user below and tap Check database. Nija creates the collections with the superuser login, used once.',
    ],
    configSchema: <ConfigField>[
      ConfigField(
        key: 'url',
        label: 'Server URL',
        kind: ConfigFieldKind.url,
        placeholder: 'https://pb.example.com',
      ),
      ConfigField(
        key: 'auth_collection',
        label: 'Auth collection',
        kind: ConfigFieldKind.text,
        defaultValue: 'users',
        help: 'Collection to sign in against (users or _superusers).',
      ),
      ConfigField(
        key: 'identity',
        label: 'Email / username',
        kind: ConfigFieldKind.text,
        required: false,
        help:
            'Leave empty only if the collections allow public access (not recommended).',
      ),
      ConfigField(
        key: 'password',
        label: 'Password',
        kind: ConfigFieldKind.secret,
        required: false,
      ),
      ConfigField(
        key: 'collection',
        label: 'Items collection',
        kind: ConfigFieldKind.text,
        defaultValue: 'clip_items',
      ),
      ConfigField(
        key: 'devices_collection',
        label: 'Devices collection',
        kind: ConfigFieldKind.text,
        defaultValue: 'devices',
      ),
    ],
  );

  PocketBase? _pb;
  late String _url;
  late String _collection;
  late String _devicesCollection;
  late String _authCollection;
  String? _identity;
  String? _password;
  UnsubscribeFunc? _unsubscribe;
  StreamController<ClipItem>? _watchCtl;

  @override
  BackendDescriptor get descriptor => descriptorStatic;

  PocketBase get _c =>
      _pb ?? (throw BackendException('PocketBase not connected'));

  @override
  Future<void> connect(BackendConfig config) async {
    _collection = config.stringOr('collection', 'clip_items');
    _devicesCollection = config.stringOr('devices_collection', 'devices');
    _authCollection = config.stringOr('auth_collection', 'users');
    _identity = config.string('identity');
    _password = config.string('password');
    _url = config.require('url');
    _pb = PocketBase(_url);
  }

  Future<void> _ensureAuth() async {
    final id = _identity;
    final pw = _password;
    if (id == null || pw == null) return;
    if (_c.authStore.isValid) return;
    try {
      await _c.collection(_authCollection).authWithPassword(id, pw);
    } on ClientException catch (e) {
      throw BackendException(
        'PocketBase sign-in failed: ${_detail(e)}',
        cause: e,
        isAuth: true,
      );
    }
  }

  @override
  Future<ConnectionCheck> testConnection() async {
    final sw = Stopwatch()..start();
    try {
      final h = await _c.health.check();
      await _ensureAuth();
      return ConnectionCheck.success(
        'PocketBase ok (${h.message})',
        latency: sw.elapsed,
      );
    } catch (e) {
      return ConnectionCheck.failure(_wrap(e).message);
    }
  }

  @override
  Future<SchemaCheck> verifySchema() async {
    final missing = <String>[];
    try {
      await _ensureAuth();
      for (final (c, field) in [
        (_collection, 'sig'),
        (_devicesCollection, 'membership_sig'),
      ]) {
        try {
          final page = await _c
              .collection(c)
              .getList(perPage: 1, skipTotal: true);
          // Fields can only be inspected on an existing record; an empty
          // collection is verified on first write instead.
          if (page.items.isNotEmpty &&
              !page.items.first.data.containsKey(field)) {
            missing.add('field $c.$field');
          }
        } on ClientException catch (e) {
          if (e.statusCode == 404) {
            missing.add('collection $c');
          } else {
            rethrow;
          }
        }
      }
    } catch (e) {
      throw _wrap(e);
    }
    return missing.isEmpty
        ? const SchemaCheck.ready()
        : SchemaCheck(
            ok: false,
            missing: missing,
            hint:
                'Set it up automatically with the superuser login, or import '
                'the collections JSON from ${descriptorStatic.docsPath}.',
            canCreate: true,
            adminFields: _superuser
                ? const []
                : const [
                    ConfigField(
                      key: 'identity',
                      label: 'Superuser email',
                      kind: ConfigFieldKind.text,
                    ),
                    ConfigField(
                      key: 'password',
                      label: 'Superuser password',
                      kind: ConfigFieldKind.secret,
                    ),
                  ],
            adminNote:
                'Only a superuser may create collections. Nija signs in with '
                'it once to create them and does not keep it; it keeps '
                'syncing as the user you entered.',
            consoleUrl: '${_url.replaceFirst(RegExp(r'/+$'), '')}/_/',
            consoleLabel: 'Open PocketBase admin',
          );
  }

  bool get _superuser => _authCollection == '_superusers' && _identity != null;

  /// Fields of the two collections, as in `docs/backends/pocketbase.md`.
  static List<Map<String, Object?>> _fields(
    String owner, {
    required bool items,
  }) {
    Map<String, Object?> f(
      String name,
      String type, [
      Map<String, Object?> o = const {},
    ]) => {'name': name, 'type': type, ...o};
    const req = {'required': true};
    return items
        ? [
            f('clip_id', 'text', {'required': true, 'max': 64}),
            f('device_id', 'text', req),
            f('device_name', 'text'),
            f('content_type', 'text', req),
            f('content', 'text', {'max': 2000000}),
            f('blob_ref', 'text'),
            f('blob', 'file', {'maxSelect': 1, 'maxSize': 26214400}),
            f('content_hash', 'text', req),
            f('size_bytes', 'number'),
            f('encrypted', 'bool'),
            f('nonce', 'text'),
            f('created_at', 'date', req),
            f('updated_at', 'date', req),
            f('deleted_at', 'date'),
            f('target_device_id', 'text'),
            f('key_version', 'number'),
            f('sig', 'text'),
            if (owner.isNotEmpty)
              f('owner', 'relation', {'collectionId': owner, 'maxSelect': 1}),
          ]
        : [
            f('device_id', 'text', req),
            f('name', 'text'),
            f('platform', 'text'),
            f('last_seen', 'date', req),
            f('app_version', 'text'),
            f('status', 'text'),
            f('role', 'text'),
            f('expires_at', 'date'),
            f('paired_by', 'text'),
            f('sign_pub', 'text'),
            f('box_pub', 'text'),
            f('admin', 'bool'),
            f('admin_pub', 'text'),
            f('membership_version', 'number'),
            f('membership_sig', 'text'),
            f('key_version', 'number'),
            f('key_envelope', 'text', {'max': 4096}),
            f('permissions', 'text'),
            f('admin_envelope', 'text', {'max': 4096}),
            if (owner.isNotEmpty)
              f('owner', 'relation', {'collectionId': owner, 'maxSelect': 1}),
          ];
  }

  @override
  Future<void> createSchema({Map<String, String> admin = const {}}) async {
    final id = admin['identity']?.trim() ?? '';
    final pw = admin['password'] ?? '';
    final PocketBase su;
    if (id.isNotEmpty && pw.isNotEmpty) {
      su = PocketBase(_url);
      try {
        await su.collection('_superusers').authWithPassword(id, pw);
      } on ClientException catch (e) {
        su.close();
        throw BackendException(
          'PocketBase superuser sign-in failed: ${_detail(e)}',
          cause: e,
          isAuth: true,
        );
      }
    } else if (_superuser) {
      await _ensureAuth();
      su = _c;
    } else {
      throw BackendException(
        'Creating collections needs a PocketBase superuser.',
        isAuth: true,
      );
    }
    try {
      // Rows belong to the user Nija signs in as; the rules scope them to
      // it. Without a sign-in the collections are public, as the docs
      // describe for a private LAN.
      final signedIn = _identity != null && _password != null;
      var owner = '';
      if (signedIn) {
        final users = _authCollection == '_superusers'
            ? 'users'
            : _authCollection;
        try {
          owner = (await su.collections.getOne(users)).id;
        } on ClientException catch (e) {
          if (e.statusCode != 404) rethrow;
        }
      }
      final rule = !signedIn
          ? ''
          : owner.isEmpty
          ? "@request.auth.id != ''"
          : "@request.auth.id != '' && owner = @request.auth.id";
      for (final (name, items) in [
        (_collection, true),
        (_devicesCollection, false),
      ]) {
        final fields = _fields(owner, items: items);
        final CollectionModel? have;
        try {
          have = await su.collections.getOne(name);
        } on ClientException catch (e) {
          if (e.statusCode != 404) rethrow;
          final key = items ? 'clip_id' : 'device_id';
          await su.collections.create(
            body: {
              'name': name,
              'type': 'base',
              'fields': fields,
              'indexes': [
                'CREATE UNIQUE INDEX idx_${name}_$key ON $name ($key)',
                if (items)
                  'CREATE INDEX idx_${name}_updated_at ON $name (updated_at)',
              ],
              for (final r in const [
                'listRule',
                'viewRule',
                'createRule',
                'updateRule',
                'deleteRule',
              ])
                r: rule,
            },
          );
          continue;
        }
        // An older collection: add the fields it lacks, keep the rest.
        final names = {for (final f in have.fields) f.name};
        final add = [
          for (final f in fields)
            if (!names.contains(f['name'])) f,
        ];
        if (add.isEmpty) continue;
        await su.collections.update(
          have.id,
          body: {
            'fields': [for (final f in have.fields) f.toJson(), ...add],
          },
        );
      }
    } catch (e) {
      throw _wrap(e);
    } finally {
      if (!identical(su, _pb)) su.close();
    }
  }

  /// Signed-in record id, used to stamp `owner` so collection rules can
  /// scope rows per user.
  String? get _ownerId => _c.authStore.record?.id;

  Map<String, dynamic> _body(ClipItem i) => <String, dynamic>{
    ...i.toMap()..remove('id'),
    'clip_id': i.id,
    if (_ownerId != null) 'owner': _ownerId,
  };

  bool _itemSchemaChecked = false;

  @override
  Future<void> upsert(List<ClipItem> items) async {
    try {
      await _ensureAuth();
      final col = _c.collection(_collection);
      for (final item in items) {
        final existing = await _findByClipId(item.id);
        final rec = existing == null
            ? await col.create(body: _body(item))
            : await col.update(existing.id, body: _body(item));
        if (!_itemSchemaChecked) {
          _assertField(rec, 'target_device_id', _collection);
          _assertField(rec, 'sig', _collection);
          _itemSchemaChecked = true;
        }
      }
    } catch (e) {
      throw _wrap(e);
    }
  }

  Future<RecordModel?> _findByClipId(String clipId) async {
    try {
      return await _c
          .collection(_collection)
          .getFirstListItem('clip_id = "$clipId"');
    } on ClientException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<List<ClipItem>> pullSince(
    DateTime? cursor, {
    required String excludeDeviceId,
    int limit = 500,
  }) async {
    try {
      await _ensureAuth();
      final filters = <String>['device_id != "$excludeDeviceId"'];
      if (cursor != null) {
        // PocketBase stores dates as "YYYY-MM-DD HH:MM:SS.sssZ".
        filters.add('updated_at > "${_pbDate(cursor)}"');
      }
      final res = await _c
          .collection(_collection)
          .getList(
            perPage: limit,
            skipTotal: true,
            filter: filters.join(' && '),
            sort: '+updated_at',
          );
      return res.items.map(_toItem).toList();
    } catch (e) {
      throw _wrap(e);
    }
  }

  @override
  Stream<ClipItem> watch({required String excludeDeviceId}) {
    final ctl = _watchCtl ??= StreamController<ClipItem>.broadcast(
      onListen: () async {
        try {
          await _ensureAuth();
          _unsubscribe = await _c.collection(_collection).subscribe('*', (e) {
            final r = e.record;
            if (r == null || r.getStringValue('device_id') == excludeDeviceId) {
              return;
            }
            try {
              _watchCtl?.add(_toItem(r));
            } catch (err) {
              _watchCtl?.addError(_wrap(err));
            }
          });
        } catch (e) {
          _watchCtl?.addError(_wrap(e));
        }
      },
      onCancel: () async {
        await _unsubscribe?.call();
        _unsubscribe = null;
      },
    );
    return ctl.stream;
  }

  @override
  Future<void> tombstone(String id, DateTime now) async {
    try {
      await _ensureAuth();
      final rec = await _findByClipId(id);
      if (rec == null) return;
      final ts = now.toUtc().toIso8601String();
      await _c
          .collection(_collection)
          .update(
            rec.id,
            body: {'deleted_at': ts, 'updated_at': ts, 'content': ''},
          );
    } catch (e) {
      throw _wrap(e);
    }
  }

  Future<RecordModel?> _findDevice(String id) async {
    try {
      return await _c
          .collection(_devicesCollection)
          .getFirstListItem('device_id = "$id"');
    } on ClientException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// PocketBase silently drops fields the collection does not declare, which
  /// would turn "block" into a no-op. Fail loudly instead.
  static void _assertField(RecordModel r, String field, String collection) {
    if (!r.data.containsKey(field)) {
      throw BackendException(
        'PocketBase collection "$collection" has no "$field" field; import the upgraded schema from ${descriptorStatic.docsPath}',
        isAuth: true,
      );
    }
  }

  @override
  Future<void> registerDevice(Device device) async {
    try {
      await _ensureAuth();
      final col = _c.collection(_devicesCollection);
      final existing = await _findDevice(device.id);
      if (existing == null) {
        await col.create(
          body: <String, dynamic>{
            ...device.toMap()..remove('id'),
            'device_id': device.id,
            if (_ownerId != null) 'owner': _ownerId,
          },
        );
      } else {
        // Presence only: never touch status / role / expires_at / paired_by.
        await col.update(
          existing.id,
          body: <String, dynamic>{...device.presenceMap()..remove('id')},
        );
      }
    } catch (e) {
      throw _wrap(e);
    }
  }

  @override
  Future<void> updateDevice(Device device) async {
    try {
      await _ensureAuth();
      final col = _c.collection(_devicesCollection);
      final body = <String, dynamic>{
        ...device.toMap()..remove('id'),
        'device_id': device.id,
        if (_ownerId != null) 'owner': _ownerId,
      };
      final existing = await _findDevice(device.id);
      final rec = existing == null
          ? await col.create(body: body)
          : await col.update(existing.id, body: body);
      _assertField(rec, 'status', _devicesCollection);
      _assertField(rec, 'membership_sig', _devicesCollection);
      if (device.permissionNames.isNotEmpty) {
        _assertField(rec, 'permissions', _devicesCollection);
      }
      if (device.adminEnvelope != null) {
        _assertField(rec, 'admin_envelope', _devicesCollection);
      }
    } catch (e) {
      throw _wrap(e);
    }
  }

  @override
  Future<void> deleteDevice(String id) async {
    try {
      await _ensureAuth();
      final existing = await _findDevice(id);
      if (existing != null) {
        await _c.collection(_devicesCollection).delete(existing.id);
      }
    } catch (e) {
      throw _wrap(e);
    }
  }

  @override
  Future<List<Device>> listDevices() async {
    try {
      await _ensureAuth();
      final res = await _c
          .collection(_devicesCollection)
          .getList(perPage: 200, sort: '-last_seen');
      return res.items
          .map(
            (r) => Device.fromMap(<String, Object?>{
              'id': r.getStringValue('device_id'),
              for (final k in const [
                'name',
                'platform',
                'last_seen',
                'status',
                'role',
                'expires_at',
                'paired_by',
                'app_version',
                'sign_pub',
                'box_pub',
                'admin_pub',
                'membership_sig',
                'key_envelope',
              ])
                k: _nullIfEmpty(r.get<Object?>(k)),
              for (final k in Device.grantKeys)
                if (r.data.containsKey(k)) k: r.get<Object?>(k),
              'admin': r.get<Object?>('admin') == true,
              'membership_version': r.get<Object?>('membership_version'),
              'key_version': r.get<Object?>('key_version'),
            }),
          )
          .toList();
    } catch (e) {
      throw _wrap(e);
    }
  }

  @override
  Future<int> purgeBefore(DateTime before) async {
    try {
      await _ensureAuth();
      final col = _c.collection(_collection);
      var n = 0;
      while (true) {
        final page = await col.getList(
          perPage: 100,
          skipTotal: true,
          filter: 'updated_at < "${_pbDate(before)}"',
        );
        if (page.items.isEmpty) return n;
        for (final r in page.items) {
          await col.delete(r.id);
          n++;
        }
      }
    } catch (e) {
      throw _wrap(e);
    }
  }

  @override
  Future<void> dispose() async {
    await _watchCtl?.close();
    _watchCtl = null;
    await _unsubscribe?.call();
    _unsubscribe = null;
    _pb?.close();
    _pb = null;
  }

  ClipItem _toItem(RecordModel r) {
    final m = <String, Object?>{
      for (final k in const [
        'device_id',
        'device_name',
        'content_type',
        'content',
        'blob_ref',
        'content_hash',
        'nonce',
        'created_at',
        'updated_at',
        'deleted_at',
        'target_device_id',
        'sig',
      ])
        k: _nullIfEmpty(r.get<Object?>(k)),
      'id': r.getStringValue('clip_id'),
      'size_bytes': r.get<Object?>('size_bytes'),
      'key_version': r.get<Object?>('key_version'),
      'encrypted': r.get<Object?>('encrypted') == true,
    };
    return ClipItem.fromMap(m);
  }

  static Object? _nullIfEmpty(Object? v) =>
      (v is String && v.isEmpty) ? null : v;

  /// PocketBase keeps milliseconds and compares dates as text, so a
  /// cursor with microseconds would sort after the row it came from and
  /// pull that row again.
  static String _pbDate(DateTime d) => DateTime.fromMillisecondsSinceEpoch(
    d.millisecondsSinceEpoch,
    isUtc: true,
  ).toIso8601String().replaceFirst('T', ' ');

  static String _detail(ClientException e) {
    final msg = e.response['message'];
    return msg is String && msg.isNotEmpty ? msg : 'HTTP ${e.statusCode}';
  }

  BackendException _wrap(Object e) {
    if (e is BackendException) return e;
    if (e is ClientException) {
      return BackendException(
        redactSecrets('PocketBase: ${_detail(e)}'),
        cause: e,
        isAuth: e.statusCode == 401 || e.statusCode == 403,
        isTransient: e.statusCode == 0 || e.statusCode >= 500,
      );
    }
    return BackendException(
      redactSecrets('PocketBase: $e'),
      cause: e,
      isTransient: true,
    );
  }
}
