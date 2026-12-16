import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:nija_core/src/backend/sync_backend.dart';
import 'package:nija_core/src/backends/supabase/supabase_backend.dart';
import 'package:nija_core/src/util/redact.dart';

const String _api = 'https://api.supabase.com';

final Random _random = Random.secure();

/// URL-safe random string from [bytes] random bytes, without padding.
String _randomToken(int bytes) => base64Url
    .encode(List<int>.generate(bytes, (_) => _random.nextInt(256)))
    .replaceAll('=', '');

String _hex(int bytes) => List<String>.generate(
  bytes,
  (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

/// One sign-in attempt: where to send the user, and what proves the answer
/// belongs to this attempt.
class SupabaseSignIn {
  SupabaseSignIn._(this.url, this.state, this._verifier);

  /// Supabase's consent page for this attempt.
  final Uri url;

  /// Random value the answer must carry back.
  final String state;

  final String _verifier;
}

/// Tokens for the Supabase Management API, held only for the setup.
class SupabaseTokens {
  /// Creates tokens.
  const SupabaseTokens({required this.accessToken, this.refreshToken});

  /// Bearer token for api.supabase.com.
  final String accessToken;

  /// Used only to revoke the grant once setup is done.
  final String? refreshToken;
}

/// "Sign in with Supabase": OAuth 2 with PKCE against the Management API.
///
/// The user signs in on supabase.com and approves Nija; the answer comes
/// back to [redirectUri] on this device. The tokens never leave the device
/// and are revoked when setup is done, so Nija keeps no access to the
/// account.
class SupabaseOAuth {
  /// Creates a client for the registered OAuth app.
  SupabaseOAuth({
    required this.clientId,
    required this.clientSecret,
    required this.redirectUri,
    Dio? dio,
  }) : _dio = dio ?? _apiDio(),
       _ownsDio = dio == null;

  /// OAuth app id.
  final String clientId;

  /// OAuth app secret. A native app cannot keep it secret; PKCE is what
  /// protects the exchange.
  final String clientSecret;

  /// Where Supabase sends the answer.
  final String redirectUri;

  final Dio _dio;
  final bool _ownsDio;

  /// What Nija asks for: list organizations and projects, create one, run
  /// the setup SQL, make and delete the temporary key, turn off sign-ups.
  static const List<String> scopes = [
    'organizations:read',
    'projects:read',
    'projects:write',
    'database:write',
    'secrets:read',
    'secrets:write',
    'auth:write',
  ];

  /// Starts a sign-in.
  SupabaseSignIn begin() {
    final verifier = _randomToken(48);
    final state = _randomToken(16);
    final challenge = base64Url
        .encode(sha256.convert(ascii.encode(verifier)).bytes)
        .replaceAll('=', '');
    final url = Uri.parse('$_api/v1/oauth/authorize').replace(
      queryParameters: {
        'client_id': clientId,
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope': scopes.join(' '),
        'state': state,
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
      },
    );
    return SupabaseSignIn._(url, state, verifier);
  }

  /// Exchanges the answer Supabase sent to [redirectUri] for tokens.
  Future<SupabaseTokens> finish(SupabaseSignIn signIn, Uri callback) async {
    final q = callback.queryParameters;
    final error = q['error'];
    if (error != null) {
      throw BackendException(
        error == 'access_denied'
            ? 'Sign-in was cancelled.'
            : 'Supabase sign-in failed: ${q['error_description'] ?? error}',
        isAuth: true,
      );
    }
    if (q['state'] != signIn.state) {
      throw BackendException(
        'That sign-in answer is not for this request. Try again.',
        isAuth: true,
      );
    }
    final code = q['code'];
    if (code == null || code.isEmpty) {
      throw BackendException('Supabase sent no sign-in code.', isAuth: true);
    }
    try {
      final r = await _dio.post<Map<String, Object?>>(
        '/v1/oauth/token',
        data: {
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': redirectUri,
          'code_verifier': signIn._verifier,
          'client_id': clientId,
        },
        options: Options(
          contentType: Headers.formUrlEncodedContentType,
          headers: {
            if (clientSecret.isNotEmpty)
              'Authorization':
                  'Basic ${base64Encode(utf8.encode('$clientId:$clientSecret'))}',
          },
        ),
      );
      final body = r.data ?? const {};
      final access = body['access_token'];
      if (access is! String || access.isEmpty) {
        throw BackendException('Supabase sent no access token.', isAuth: true);
      }
      return SupabaseTokens(
        accessToken: access,
        refreshToken: body['refresh_token'] as String?,
      );
    } on DioException catch (e) {
      throw _apiError(e, 'finish signing in');
    }
  }

  /// Withdraws the grant so the tokens stop working. Best effort: a failure
  /// leaves an access token that expires on its own.
  Future<bool> revoke(SupabaseTokens tokens) async {
    final refresh = tokens.refreshToken;
    if (refresh == null || refresh.isEmpty) return false;
    try {
      await _dio.post<Object?>(
        '/v1/oauth/revoke',
        data: {
          'client_id': clientId,
          'client_secret': clientSecret,
          'refresh_token': refresh,
        },
      );
      return true;
    } on DioException {
      return false;
    }
  }

  /// Releases the HTTP client.
  void close() {
    if (_ownsDio) _dio.close();
  }
}

/// A Supabase organization the user belongs to.
class SupabaseOrg {
  /// Creates an organization.
  const SupabaseOrg({required this.slug, required this.name});

  /// Organization slug.
  final String slug;

  /// Display name.
  final String name;
}

/// A Supabase project.
class SupabaseProject {
  /// Creates a project.
  const SupabaseProject({
    required this.ref,
    required this.name,
    required this.status,
    this.orgSlug,
    this.region,
  });

  factory SupabaseProject._fromJson(Map<String, Object?> j) => SupabaseProject(
    ref: j['ref']! as String,
    name: (j['name'] ?? '') as String,
    status: (j['status'] ?? 'UNKNOWN') as String,
    orgSlug: j['organization_slug'] as String?,
    region: j['region'] as String?,
  );

  /// Project ref (the subdomain).
  final String ref;

  /// Display name.
  final String name;

  /// `ACTIVE_HEALTHY`, `COMING_UP`, `INACTIVE` (paused), ...
  final String status;

  /// Owning organization.
  final String? orgSlug;

  /// Region code.
  final String? region;

  /// Project URL for the client libraries.
  String get url => 'https://$ref.supabase.co';

  /// Running and answering.
  bool get ready => status == 'ACTIVE_HEALTHY';

  /// Paused by Supabase (free projects pause after a week without use).
  bool get paused => status == 'INACTIVE' || status == 'PAUSING';
}

/// A temporary API key created for one step of the setup.
class SupabaseApiKey {
  /// Creates a key.
  const SupabaseApiKey({required this.id, required this.key});

  /// Key id, for deleting it.
  final String id;

  /// Key value.
  final String key;
}

/// The Supabase Management API calls the setup needs.
class SupabaseManagement {
  /// Creates a client that acts with [accessToken].
  SupabaseManagement(String accessToken, {Dio? dio})
    : _dio = dio ?? _apiDio(),
      _ownsDio = dio == null {
    _dio.options.headers['Authorization'] = 'Bearer $accessToken';
  }

  final Dio _dio;
  final bool _ownsDio;

  /// Wait before retrying a read the connection dropped; grows per attempt.
  Duration retryDelay = const Duration(milliseconds: 800);

  Future<T> _call<T>(String what, Future<T> Function() run) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await run();
      } on DioException catch (e) {
        // A dropped connection is retried for reads only: a write may have
        // arrived (a second project, a second key).
        final retry =
            e.response == null &&
            e.requestOptions.method == 'GET' &&
            attempt < 3;
        if (!retry) throw _apiError(e, what);
        await Future<void>.delayed(retryDelay * attempt);
      }
    }
  }

  /// Organizations the user belongs to.
  Future<List<SupabaseOrg>> organizations() =>
      _call('list your organizations', () async {
        final r = await _dio.get<List<Object?>>('/v1/organizations');
        return [
          for (final o in r.data ?? const <Object?>[])
            if (o is Map)
              SupabaseOrg(
                slug: o['slug']! as String,
                name: (o['name'] ?? o['slug']) as String,
              ),
        ];
      });

  /// Projects the user can manage.
  Future<List<SupabaseProject>> projects() => _call(
    'list your projects',
    () async {
      final r = await _dio.get<List<Object?>>('/v1/projects');
      return [
        for (final p in r.data ?? const <Object?>[])
          if (p is Map) SupabaseProject._fromJson(Map<String, Object?>.from(p)),
      ];
    },
  );

  /// One project.
  Future<SupabaseProject> project(String ref) =>
      _call('read project $ref', () async {
        final r = await _dio.get<Map<String, Object?>>('/v1/projects/$ref');
        return SupabaseProject._fromJson(r.data!);
      });

  /// The region Supabase recommends for [orgSlug] from where this request
  /// comes from, as a `region_selection` value; `null` lets Supabase pick.
  Future<Map<String, String>?> recommendedRegion(String orgSlug) async {
    try {
      final r = await _dio.get<Map<String, Object?>>(
        '/v1/projects/available-regions',
        queryParameters: {'organization_slug': orgSlug},
      );
      final rec = r.data?['recommendations'];
      if (rec is! Map) return null;
      final specific = rec['specific'];
      if (specific is List && specific.isNotEmpty && specific.first is Map) {
        final code = (specific.first as Map)['code'];
        if (code is String) return {'type': 'specific', 'code': code};
      }
      final group = rec['smartGroup'];
      if (group is Map && group['code'] is String) {
        return {'type': 'smartGroup', 'code': group['code'] as String};
      }
      return null;
    } on DioException {
      // A beta endpoint; creating the project works without it.
      return null;
    }
  }

  /// Creates a project in [orgSlug].
  Future<SupabaseProject> createProject({
    required String orgSlug,
    required String name,
    required String dbPassword,
    Map<String, String>? region,
  }) => _call('create the project', () async {
    final r = await _dio.post<Map<String, Object?>>(
      '/v1/projects',
      data: {
        'organization_slug': orgSlug,
        'name': name,
        'db_pass': dbPassword,
        'region_selection': ?region,
      },
    );
    return SupabaseProject._fromJson(r.data!);
  });

  /// Whether the auth, database and REST services of [ref] all answer.
  Future<bool> servicesHealthy(String ref) async {
    try {
      final r = await _dio.get<List<Object?>>(
        '/v1/projects/$ref/health',
        queryParameters: {'services': 'auth,db,rest'},
      );
      final list = r.data ?? const <Object?>[];
      return list.isNotEmpty &&
          list.every((s) => s is Map && s['status'] == 'ACTIVE_HEALTHY');
    } on DioException {
      return false;
    }
  }

  /// Runs [sql] as the database owner and returns the rows.
  Future<List<Map<String, Object?>>> query(String ref, String sql) =>
      _call('change the database', () async {
        final r = await _dio.post<Object?>(
          '/v1/projects/$ref/database/query',
          data: {'query': sql},
        );
        final data = r.data;
        return [
          if (data is List)
            for (final row in data)
              if (row is Map) Map<String, Object?>.from(row),
        ];
      });

  /// The project's publishable key (or the legacy anon key on projects
  /// that have no publishable key).
  Future<String> publishableKey(String ref) =>
      _call('read the project keys', () async {
        final r = await _dio.get<List<Object?>>('/v1/projects/$ref/api-keys');
        final keys = [
          for (final k in r.data ?? const <Object?>[])
            if (k is Map) Map<String, Object?>.from(k),
        ];
        String? pick(bool Function(Map<String, Object?>) test) {
          for (final k in keys) {
            final v = k['api_key'];
            if (test(k) && v is String && v.isNotEmpty) return v;
          }
          return null;
        }

        final key =
            pick((k) => k['type'] == 'publishable') ??
            pick((k) => k['type'] == 'legacy' && k['name'] == 'anon');
        if (key == null) {
          throw BackendException('Project $ref has no publishable key.');
        }
        return key;
      });

  /// Creates a secret key named [name]; delete it with [deleteApiKey].
  Future<SupabaseApiKey> createSecretKey(String ref, String name) =>
      _call('create a temporary key', () async {
        final r = await _dio.post<Map<String, Object?>>(
          '/v1/projects/$ref/api-keys',
          queryParameters: {'reveal': 'true'},
          data: {
            'type': 'secret',
            'name': name,
            'description': 'Temporary key used by Nija setup',
          },
        );
        final id = r.data?['id'];
        final key = r.data?['api_key'];
        if (id is! String || key is! String || key.isEmpty) {
          throw BackendException('Supabase did not return the new key.');
        }
        return SupabaseApiKey(id: id, key: key);
      });

  /// Deletes API key [id].
  Future<void> deleteApiKey(String ref, String id) => _call(
    'remove the temporary key',
    () => _dio.delete<Object?>('/v1/projects/$ref/api-keys/$id'),
  );

  /// Changes the project's auth settings.
  Future<void> updateAuthConfig(String ref, Map<String, Object?> changes) =>
      _call(
        'change the sign-in settings',
        () =>
            _dio.patch<Object?>('/v1/projects/$ref/config/auth', data: changes),
      );

  /// Releases the HTTP client.
  void close() {
    if (_ownsDio) _dio.close();
  }
}

/// Where [SupabaseProvisioner.setUp] is.
enum SupabaseSetupStep {
  /// Waiting for a new project to start.
  startingProject,

  /// Creating the tables, policies and realtime.
  creatingTables,

  /// Creating the account the devices sign in with.
  creatingAccount,

  /// Turning off public sign-ups.
  lockingDown,
}

/// Sets up a Supabase project for Nija with the Management API.
///
/// The result is a project where the publishable key alone reads nothing:
/// rows belong to one generated sync account, row level security lets
/// only that account see them, and (on a project made for Nija) nobody
/// else can sign up. Devices sign in as the sync account; its password
/// exists only in their credential stores and in pairing codes.
class SupabaseProvisioner {
  /// Creates a provisioner acting through [api].
  SupabaseProvisioner(
    this.api, {
    this._projectDio,
    this.pollInterval = const Duration(seconds: 5),
    this.startTimeout = const Duration(minutes: 10),
  });

  /// Management API client.
  final SupabaseManagement api;

  /// How often to check a starting project.
  final Duration pollInterval;

  /// How long a new project may take to start.
  final Duration startTimeout;

  final Dio? _projectDio;

  /// Domain of the generated sync account's email. Reserved (RFC 2606), so
  /// no mail can ever be delivered for it.
  static const String accountDomain = 'nija.invalid';

  /// Things that went wrong without stopping the setup, for the user to
  /// tidy up.
  final List<String> warnings = [];

  /// Creates a project for Nija in [org], in the region Supabase
  /// recommends. Its database password is random and not kept: the setup
  /// goes through the Management API and the app through the REST API, so
  /// nothing needs it. It can be reset in the dashboard.
  Future<SupabaseProject> createProject(
    SupabaseOrg org, {
    String name = 'nija',
  }) async => await api.createProject(
    orgSlug: org.slug,
    name: name,
    dbPassword: _randomToken(24),
    region: await api.recommendedRegion(org.slug),
  );

  /// Whether [ref] already has Nija tables, which means another group
  /// may live there. Setting it up again starts a separate group: the
  /// clips already there stay, but this device cannot read them.
  Future<bool> hasNijaTables(String ref) async {
    final rows = await api.query(
      ref,
      "select to_regclass('public.clip_items') is not null as present;",
    );
    return rows.isNotEmpty && rows.first['present'] == true;
  }

  /// Waits until [ref] is running, then sets it up and returns the values
  /// for the Supabase backend form. Turns off public sign-ups when
  /// [lockSignups] (for a project made for Nija; another app may rely on
  /// them in an existing one).
  Future<Map<String, String>> setUp(
    String ref, {
    required bool lockSignups,
    void Function(SupabaseSetupStep step)? onStep,
  }) async {
    onStep?.call(SupabaseSetupStep.startingProject);
    final project = await waitUntilReady(ref);
    onStep?.call(SupabaseSetupStep.creatingTables);
    const items = 'clip_items';
    const devices = 'devices';
    await api.query(
      ref,
      SupabaseBackend.setupSql(items: items, devices: devices, signedIn: true),
    );
    final publishable = await api.publishableKey(ref);
    onStep?.call(SupabaseSetupStep.creatingAccount);
    final email = 'sync-${_hex(8)}@$accountDomain';
    final password = _randomToken(32);
    await _createAccount(project, email, password);
    if (lockSignups) {
      onStep?.call(SupabaseSetupStep.lockingDown);
      await api.updateAuthConfig(ref, {
        'disable_signup': true,
        'external_anonymous_users_enabled': false,
      });
    }
    return {
      'url': project.url,
      'anon_key': publishable,
      'email': email,
      'password': password,
      'table': items,
      'devices_table': devices,
    };
  }

  /// Polls [ref] until it and its services are up.
  Future<SupabaseProject> waitUntilReady(String ref) async {
    final deadline = DateTime.now().add(startTimeout);
    while (true) {
      final p = await api.project(ref);
      if (p.paused) {
        throw BackendException(
          'Project ${p.name} is paused. Restore it in the Supabase '
          'dashboard, then try again.',
        );
      }
      if (p.status == 'INIT_FAILED' || p.status == 'REMOVED') {
        throw BackendException(
          'Supabase could not start project ${p.name} (${p.status}).',
        );
      }
      if (p.ready && await api.servicesHealthy(ref)) return p;
      if (DateTime.now().isAfter(deadline)) {
        throw BackendException(
          'Project ${p.name} is taking long to start. Try again in a few '
          'minutes.',
          isTransient: true,
        );
      }
      await Future<void>.delayed(pollInterval);
    }
  }

  /// Creates the sync account through the project's auth admin API with a
  /// secret key made for this one call and deleted right after, so the
  /// project's own secret keys are never read.
  Future<void> _createAccount(
    SupabaseProject project,
    String email,
    String password,
  ) async {
    final temp = await api.createSecretKey(
      project.ref,
      'nija_setup_${_hex(4)}',
    );
    final dio =
        _projectDio ??
        Dio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 15),
            receiveTimeout: const Duration(seconds: 30),
          ),
        );
    try {
      await dio.post<Object?>(
        '${project.url}/auth/v1/admin/users',
        data: {'email': email, 'password': password, 'email_confirm': true},
        options: Options(headers: {'apikey': temp.key}),
      );
    } on DioException catch (e) {
      throw _apiError(e, 'create the sync account');
    } finally {
      if (_projectDio == null) dio.close();
      try {
        await api.deleteApiKey(project.ref, temp.id);
      } on BackendException {
        warnings.add(
          'Could not remove the temporary key used for setup. Delete the '
          'key named nija_setup_… in Project Settings → API Keys.',
        );
      }
    }
  }
}

Dio _apiDio() => Dio(
  BaseOptions(
    baseUrl: _api,
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 60),
  ),
);

/// What went wrong below HTTP, for an error the user may report.
String _cause(DioException e) => switch (e.type) {
  DioExceptionType.connectionTimeout ||
  DioExceptionType.sendTimeout ||
  DioExceptionType.receiveTimeout => 'timed out',
  DioExceptionType.badCertificate => 'certificate not trusted',
  _ => e.error?.runtimeType.toString() ?? e.type.name,
};

BackendException _apiError(DioException e, String what) {
  final status = e.response?.statusCode;
  final body = e.response?.data;
  final detail = body is Map
      ? (body['message'] ??
            body['msg'] ??
            body['error_description'] ??
            body['error'])
      : null;
  return BackendException(
    redactSecrets(switch (status) {
      null =>
        'Could not reach Supabase to $what (${_cause(e)}). Check the '
            'connection.',
      401 => 'Supabase sign-in expired. Sign in again.',
      403 =>
        'Supabase did not allow Nija to $what'
            '${detail == null ? '' : ': $detail'}',
      429 => 'Supabase is rate limiting requests; try again in a minute.',
      _ =>
        'Supabase could not $what (HTTP $status)'
            '${detail == null ? '' : ': $detail'}',
    }),
    cause: e,
    isAuth: status == 401 || status == 403,
    isTransient: status == null || status == 429 || status >= 500,
  );
}
