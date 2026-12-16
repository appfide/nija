import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:nija/features/supabase/oauth_transport.dart';
import 'package:nija/ui/widgets/section_card.dart';
import 'package:nija_core/nija_core.dart';
import 'package:url_launcher/url_launcher.dart';

/// How the sign-in reaches the browser; replaced in tests.
final oauthTransportProvider = Provider<OAuthTransport Function()>(
  (_) => OAuthTransport.forPlatform,
);

/// The OAuth app (id, secret) this build signs in with; empty id when the
/// build has none. Replaced in tests.
final supabaseOAuthClientProvider = Provider<(String, String)>(
  (_) => (SupabaseOAuthConfig.clientId, SupabaseOAuthConfig.clientSecret),
);

/// HTTP client for api.supabase.com and the project; `null` uses real ones.
/// Replaced in tests.
final supabaseDioProvider = Provider<Dio? Function()>(
  (_) =>
      () => null,
);

/// What the sign-in produced: the Supabase form values, and anything the
/// user should tidy up.
class SupabaseConnectResult {
  /// Creates a result.
  const SupabaseConnectResult(this.values, this.warnings);

  /// Values for the Supabase backend form.
  final Map<String, String> values;

  /// Non-fatal problems.
  final List<String> warnings;
}

/// Runs Sign in with Supabase and returns the form values, or `null` when
/// the user gave up.
Future<SupabaseConnectResult?> connectSupabase(BuildContext context) =>
    Navigator.of(context).push(
      MaterialPageRoute<SupabaseConnectResult>(
        fullscreenDialog: true,
        builder: (_) => const SupabaseConnectPage(),
      ),
    );

enum _Stage { signingIn, choosing, working, failed }

enum _Step { create, start, check, tables, account, lock }

/// Sign in with Supabase, pick or create a project, and set it up.
class SupabaseConnectPage extends ConsumerStatefulWidget {
  /// Creates the page.
  const SupabaseConnectPage({super.key});

  @override
  ConsumerState<SupabaseConnectPage> createState() =>
      _SupabaseConnectPageState();
}

class _SupabaseConnectPageState extends ConsumerState<SupabaseConnectPage> {
  late final OAuthTransport _transport = ref.read(oauthTransportProvider)();
  late final SupabaseOAuth _oauth = SupabaseOAuth(
    clientId: ref.read(supabaseOAuthClientProvider).$1,
    clientSecret: ref.read(supabaseOAuthClientProvider).$2,
    redirectUri: _transport.redirectUri,
    dio: ref.read(supabaseDioProvider)(),
  );
  SupabaseTokens? _tokens;
  SupabaseManagement? _api;

  _Stage _stage = _Stage.signingIn;
  String? _error;
  List<SupabaseOrg> _orgs = const [];
  List<SupabaseProject> _projects = const [];

  /// `new:<org slug>` or a project ref.
  String? _choice;

  /// A project this page created, reused when a later step is retried.
  String? _createdRef;
  final List<_Step> _steps = [];
  _Step? _current;

  @override
  void initState() {
    super.initState();
    unawaited(_signIn());
  }

  @override
  void dispose() {
    _transport.cancel();
    unawaited(_release());
    super.dispose();
  }

  /// Withdraws the grant: Nija keeps no access to the account.
  Future<void> _release() async {
    final t = _tokens;
    _tokens = null;
    _api?.close();
    _api = null;
    if (t != null) await _oauth.revoke(t);
    _oauth.close();
  }

  void _fail(Object e) {
    if (!mounted) return;
    setState(() {
      _stage = _Stage.failed;
      _error = switch (e) {
        BackendException(:final message) => message,
        OAuthCancelled() => 'Sign-in cancelled.',
        StateError(:final message) => message,
        _ => redactSecrets('$e'),
      };
    });
  }

  Future<void> _signIn() async {
    setState(() {
      _stage = _Stage.signingIn;
      _error = null;
    });
    try {
      final attempt = _oauth.begin();
      final answer = await _transport.authorize(attempt.url);
      final tokens = await _oauth.finish(attempt, answer);
      if (!mounted) {
        await _oauth.revoke(tokens);
        return;
      }
      _tokens = tokens;
      final api = _api = SupabaseManagement(
        tokens.accessToken,
        dio: ref.read(supabaseDioProvider)(),
      );
      final (orgs, projects) = (
        await api.organizations(),
        await api.projects(),
      );
      if (!mounted) return;
      setState(() {
        _orgs = orgs;
        _projects = projects;
        _choice = orgs.isEmpty ? null : 'new:${orgs.first.slug}';
        _stage = _Stage.choosing;
      });
    } catch (e) {
      // Nothing to choose from: give the grant back, so that "Try again"
      // signs in afresh (and picks up any permissions changed meanwhile).
      final t = _tokens;
      _tokens = null;
      _api?.close();
      _api = null;
      if (t != null) unawaited(_oauth.revoke(t));
      _fail(e);
    }
  }

  Future<void> _run() async {
    final api = _api;
    final choice = _choice;
    if (api == null || choice == null) return;
    final prov = SupabaseProvisioner(
      api,
      projectDio: ref.read(supabaseDioProvider)(),
    );
    final isNew = choice.startsWith('new:');
    setState(() {
      _stage = _Stage.working;
      _error = null;
      _steps
        ..clear()
        ..addAll([
          if (isNew) ...[_Step.create, _Step.start] else _Step.check,
          _Step.tables,
          _Step.account,
          if (isNew) _Step.lock,
        ]);
      _current = _steps.first;
    });
    try {
      final String ref;
      if (isNew) {
        ref =
            _createdRef ??
            (await prov.createProject(
              _orgs.firstWhere((o) => 'new:${o.slug}' == choice),
            )).ref;
        _createdRef = ref;
      } else {
        ref = choice;
        await prov.waitUntilReady(ref);
        if (await prov.hasNijaTables(ref) && !await _confirmExisting()) {
          if (mounted) setState(() => _stage = _Stage.choosing);
          return;
        }
      }
      final values = await prov.setUp(
        ref,
        lockSignups: isNew,
        onStep: (s) {
          if (!mounted) return;
          setState(
            () => _current = switch (s) {
              SupabaseSetupStep.startingProject =>
                isNew ? _Step.start : _Step.check,
              SupabaseSetupStep.creatingTables => _Step.tables,
              SupabaseSetupStep.creatingAccount => _Step.account,
              SupabaseSetupStep.lockingDown => _Step.lock,
            },
          );
        },
      );
      await _release();
      if (!mounted) return;
      Navigator.of(context).pop(SupabaseConnectResult(values, prov.warnings));
    } catch (e) {
      _fail(e);
    }
  }

  Future<bool> _confirmExisting() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('sb-existing-dialog'),
        title: const Text('This project already has Nija data'),
        content: const Text(
          'If it belongs to your other devices, go back and use Join with a '
          'code on this device instead.\n\n'
          'Continuing starts a new, separate group in this project. The clips '
          'already there stay, but this device will not see them, and devices '
          'that use the project without signing in will stop syncing.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Go back'),
          ),
          FilledButton(
            key: const ValueKey('sb-existing-continue'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Start a new group'),
          ),
        ],
      ),
    );
    return yes ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Sign in with Supabase'),
        leading: IconButton(
          key: const ValueKey('sb-close'),
          icon: const Icon(Icons.close_rounded),
          tooltip: 'Cancel',
          onPressed: _stage == _Stage.working
              ? null
              : () => Navigator.of(context).pop(),
        ),
      ),
      body: ContentColumn(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
          children: switch (_stage) {
            _Stage.signingIn => _signingIn(theme),
            _Stage.choosing => _choosing(theme),
            _Stage.working => _working(theme),
            _Stage.failed => _failed(theme),
          },
        ),
      ),
    );
  }

  List<Widget> _signingIn(ThemeData theme) => [
    const SizedBox(height: 24),
    const Center(child: CircularProgressIndicator()),
    const SizedBox(height: 24),
    Text(
      'Sign in to Supabase in the browser and approve Nija.',
      textAlign: TextAlign.center,
      style: theme.textTheme.titleMedium,
    ),
    const SizedBox(height: 8),
    Text(
      'No account yet? Sign up there; the free plan is enough. Nija gets '
      'access only for this setup and gives it back when it is done.',
      textAlign: TextAlign.center,
      style: theme.textTheme.bodySmall,
    ),
    const SizedBox(height: 24),
    Center(
      child: TextButton(
        onPressed: () {
          _transport.cancel();
          unawaited(Future<void>.microtask(_signIn));
        },
        child: const Text('Open the sign-in page again'),
      ),
    ),
  ];

  List<Widget> _choosing(ThemeData theme) {
    if (_orgs.isEmpty) {
      return [
        Text(
          'Your Supabase account has no organization yet.',
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        const Text(
          'Create one on supabase.com (it takes a few seconds), then try '
          'again.',
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: () => launchUrl(
            Uri.parse('https://supabase.com/dashboard/new'),
            mode: LaunchMode.externalApplication,
          ),
          child: const Text('Open Supabase'),
        ),
        TextButton(onPressed: _signIn, child: const Text('Try again')),
      ];
    }
    return [
      Text(
        'Where should Nija keep your clips?',
        style: theme.textTheme.titleMedium,
      ),
      const SizedBox(height: 4),
      Text(
        'A project only for Nija is best: Nija can lock it so that only your '
        'devices can sign in.',
        style: theme.textTheme.bodySmall,
      ),
      const SizedBox(height: 12),
      RadioGroup<String>(
        groupValue: _choice,
        onChanged: (v) => setState(() => _choice = v),
        child: Column(
          children: [
            for (final o in _orgs)
              RadioListTile<String>(
                key: ValueKey('sb-new-${o.slug}'),
                value: 'new:${o.slug}',
                title: Text(
                  _orgs.length == 1
                      ? 'Create a new project'
                      : 'Create a new project in ${o.name}',
                ),
                subtitle: const Text(
                  'Recommended. Free plan, set up in about two minutes.',
                ),
              ),
            if (_projects.isNotEmpty) ...[
              const Divider(height: 24),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Or use one of your projects',
                  style: theme.textTheme.labelLarge,
                ),
              ),
              for (final p in _projects)
                RadioListTile<String>(
                  key: ValueKey('sb-project-${p.ref}'),
                  value: p.ref,
                  title: Text(p.name.isEmpty ? p.ref : p.name),
                  subtitle: Text(
                    [
                      ?p.region,
                      if (p.paused) 'paused' else if (!p.ready) 'starting',
                    ].join(' · '),
                  ),
                ),
            ],
          ],
        ),
      ),
      const SizedBox(height: 16),
      FilledButton(
        key: const ValueKey('sb-continue'),
        onPressed: _choice == null ? null : _run,
        child: const Text('Set it up'),
      ),
    ];
  }

  static String _label(_Step s) => switch (s) {
    _Step.create => 'Create the project',
    _Step.start => 'Wait for it to start (about two minutes)',
    _Step.check => 'Check the project',
    _Step.tables => 'Create the tables',
    _Step.account => 'Create a private sync account',
    _Step.lock => 'Turn off sign-ups for anyone else',
  };

  List<Widget> _working(ThemeData theme) {
    final at = _current == null ? -1 : _steps.indexOf(_current!);
    return [
      Text('Setting up your database', style: theme.textTheme.titleMedium),
      const SizedBox(height: 4),
      Text(
        'Keep Nija open until this is done.',
        style: theme.textTheme.bodySmall,
      ),
      const SizedBox(height: 16),
      for (final (i, s) in _steps.indexed)
        ListTile(
          key: ValueKey('sb-step-${s.name}'),
          leading: i < at
              ? Icon(
                  Icons.check_circle_rounded,
                  color: theme.colorScheme.primary,
                )
              : i == at
              ? const SizedBox.square(
                  dimension: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                )
              : const Icon(Icons.radio_button_unchecked_rounded),
          title: Text(_label(s)),
        ),
    ];
  }

  List<Widget> _failed(ThemeData theme) => [
    Icon(Icons.error_outline_rounded, size: 40, color: theme.colorScheme.error),
    const SizedBox(height: 12),
    Text(
      'Setup did not finish',
      textAlign: TextAlign.center,
      style: theme.textTheme.titleMedium,
    ),
    const SizedBox(height: 8),
    SelectableText(
      _error ?? '',
      key: const ValueKey('sb-error'),
      textAlign: TextAlign.center,
    ),
    const SizedBox(height: 20),
    FilledButton(
      key: const ValueKey('sb-retry'),
      onPressed: _api == null ? _signIn : _run,
      child: const Text('Try again'),
    ),
    if (_api != null)
      TextButton(
        onPressed: () => setState(() => _stage = _Stage.choosing),
        child: const Text('Choose another project'),
      ),
  ];
}
