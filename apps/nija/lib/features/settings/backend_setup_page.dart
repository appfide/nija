import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:nija/features/settings/backend_form.dart';
import 'package:nija/features/supabase/supabase_connect_page.dart';
import 'package:nija/features/sync/sync_controller.dart';
import 'package:nija/providers.dart';
import 'package:nija/ui/app_theme.dart';
import 'package:nija/ui/widgets/section_card.dart';
import 'package:nija_core/nija_core.dart';
import 'package:url_launcher/url_launcher.dart';

/// Pick a database, fill its form, test, verify schema, save.
/// Used both by onboarding and from Settings.
class BackendSetupPage extends ConsumerStatefulWidget {
  /// Creates the page. [onboarding] hides the back button and marks
  /// onboarding done on save.
  const BackendSetupPage({this.onboarding = false, super.key});

  /// Wizard mode.
  final bool onboarding;

  @override
  ConsumerState<BackendSetupPage> createState() => _BackendSetupPageState();
}

class _BackendSetupPageState extends ConsumerState<BackendSetupPage> {
  final _formKey = GlobalKey<BackendFormState>();
  late String _backendId;
  Map<String, String> _values = {};
  ConnectionCheck? _conn;
  SchemaCheck? _schema;
  bool _busy = false;
  bool _secure = true;

  /// Bumped when the form values are replaced from outside the form.
  int _formGen = 0;

  @override
  void initState() {
    super.initState();
    final s = ref.read(settingsProvider);
    _backendId = s.backendId;
    _values = Map.of(s.backendValues);
    // A first run starts on the quickest database to set up, not on
    // "this device only".
    if (widget.onboarding && _backendId == MemoryBackend.descriptorStatic.id) {
      unawaited(_switchBackend(SupabaseBackend.descriptorStatic.id));
    }
  }

  Future<void> _switchBackend(String id) async {
    if (id == _backendId) return;
    final values = await ref
        .read(settingsRepositoryProvider)
        .loadBackendValues(id);
    if (!mounted) return;
    setState(() {
      _backendId = id;
      _values = values;
      _conn = null;
      _schema = null;
    });
  }

  /// Sign in with Supabase: creates and sets up a project, then saves it
  /// like a filled-in form.
  Future<void> _signInWithSupabase() async {
    final messenger = ScaffoldMessenger.of(context);
    final result = await connectSupabase(context);
    if (result == null || !mounted) return;
    setState(() {
      _values = {..._values, ...result.values};
      _formGen++;
      _secure = true;
      _conn = null;
      _schema = null;
    });
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    await _save();
    for (final w in result.warnings) {
      messenger.showSnackBar(SnackBar(content: Text(w)));
    }
  }

  BackendConfig get _config =>
      BackendConfig(backendId: _backendId, values: _values);

  void _say(String text) => ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(content: Text(text)));

  /// Creates what [check] found missing: with the credentials in the form
  /// first, and when those may not, with an admin login or token the user
  /// enters once. Then checks again.
  Future<void> _create(SchemaCheck check) async {
    final controller = ref.read(syncControllerProvider.notifier);
    var admin = const <String, String>{};
    while (true) {
      setState(() => _busy = true);
      try {
        await controller.createSchema(_config, admin: admin);
        if (!mounted) return;
        setState(() => _busy = false);
        _say('Database set up. Checking it again.');
        await _test();
        return;
      } on BackendException catch (e) {
        if (!mounted) return;
        setState(() => _busy = false);
        if (!e.isAuth || check.adminFields.isEmpty) {
          _say(e.message);
          return;
        }
        // The saved credentials may not do it: ask for the admin ones,
        // with capture paused so copying a token is not recorded.
        controller.holdCapture(held: true);
        final Map<String, String>? entered;
        try {
          entered = await showDialog<Map<String, String>>(
            context: context,
            builder: (_) => _AdminDialog(
              check: check,
              error: admin.isEmpty ? null : e.message,
            ),
          );
        } finally {
          controller.holdCapture(held: false);
        }
        if (entered == null || !mounted) return;
        admin = entered;
      }
    }
  }

  /// Opens the database console where the setup is finished by hand, with
  /// the script on the clipboard (and already filled in where the console
  /// allows it).
  Future<void> _openConsole(SchemaCheck check) async {
    final script = check.setupScript;
    if (script != null) {
      await ref
          .read(syncControllerProvider.notifier)
          .copyTextUnrecorded(script);
    }
    await launchUrl(
      Uri.parse(check.consoleUrl!),
      mode: LaunchMode.externalApplication,
    );
    if (!mounted) return;
    _say(switch (_backendId) {
      'supabase' =>
        'The setup SQL is in the editor (and on your clipboard). Press Run, '
            'then come back and tap Check database.',
      'firestore' =>
        'The rules are on your clipboard. Replace the rules there, press '
            'Publish, then come back and tap Check database.',
      _ => 'Finish the setup there, then come back and tap Check database.',
    });
  }

  Future<void> _copySetup(String script) async {
    // Not recorded in history: it is setup text, not something the user
    // copied.
    await ref.read(syncControllerProvider.notifier).copyTextUnrecorded(script);
    if (!mounted) return;
    _say(
      _backendId == 'firestore'
          ? 'Rules copied. Publish them in Firestore → Rules, then check again.'
          : 'Setup SQL copied. Paste it into the SQL editor, run it, then '
                'check again.',
    );
  }

  Future<void> _test() async {
    if (!(_formKey.currentState?.validate() ?? true)) return;
    setState(() {
      _busy = true;
      _conn = null;
      _schema = null;
    });
    final (c, s) = await ref
        .read(syncControllerProvider.notifier)
        .probe(_config);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _conn = c;
      _schema = s;
    });
  }

  /// Whether to save although the last check failed: asks, offering to
  /// stay and fix it.
  Future<bool> _saveAnyway() async {
    final conn = _conn;
    final schema = _schema;
    final offline = conn == null || !conn.ok;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('save-not-ready'),
        title: Text(
          offline
              ? 'Nija cannot reach this database'
              : 'The database is not set up yet',
        ),
        content: Text(
          offline
              ? '${conn?.message ?? 'The check did not finish.'}\n\nCheck the address and credentials. You can save anyway and fix it later in Settings → Database; nothing syncs until it works.'
              : 'Missing: ${schema?.missing.join(', ') ?? ''}.\n\n'
                    '${schema?.canCreate ?? false ? 'Tap Set up automatically on this page to create it.' : 'Follow the steps on this page to finish it.'} '
                    'Nothing syncs until it is ready.',
        ),
        actions: [
          TextButton(
            key: const ValueKey('save-anyway'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Save anyway'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(offline ? 'Fix it' : 'Set it up'),
          ),
        ],
      ),
    );
    return yes ?? false;
  }

  Future<void> _save() async {
    if (!(_formKey.currentState?.validate() ?? true)) return;
    final messenger = ScaffoldMessenger.of(context);
    if (_backendId != MemoryBackend.descriptorStatic.id &&
        _schema?.ok != true) {
      await _test();
      if (!mounted) return;
      if (_schema?.ok != true && !await _saveAnyway()) return;
      if (!mounted) return;
    }
    final notifier = ref.read(settingsProvider.notifier);
    final previous = ref.read(settingsProvider).backendId;
    if (previous != _backendId) {
      await ref.read(localStoreProvider).resetCursor();
    }
    setState(() => _busy = true);
    final sync = ref.read(syncControllerProvider.notifier);
    void notSecured(Object e) => messenger
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(
            'Saved, but the group could not be secured yet: ${redactSecrets('$e')}. Use Settings → Devices → Secure this group once connected.',
          ),
        ),
      );
    // Keys first, settings second: the engine restarts the moment the
    // database is saved, and the clipboard is captured meanwhile (on open,
    // on resume, all the time on desktop). Saved this way, the very first
    // push is already encrypted and signed.
    var securing = false;
    if (_secure && _backendId != 'memory') {
      try {
        securing = await sync.prepareSecureNewGroup(
          ref
              .read(settingsProvider)
              .copyWith(backendId: _backendId, backendValues: _values),
        );
      } catch (e) {
        notSecured(e);
      }
    }
    await notifier.update(
      (s) => s.copyWith(
        backendId: _backendId,
        backendValues: _values,
        encryptionEnabled: securing ? true : null,
      ),
    );
    if (securing) {
      try {
        await sync.finishSecureNewGroup();
      } catch (e) {
        notSecured(e);
      }
    }
    // Leaving onboarding last: the router shows History (and its Capture
    // button) as soon as this is set.
    if (widget.onboarding) {
      await notifier.update((s) => s.copyWith(onboarded: true));
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (widget.onboarding) {
      context.go('/');
    } else {
      context.pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final registry = ref.watch(backendRegistryProvider);
    final descriptor = registry.descriptor(_backendId)!;
    final theme = Theme.of(context);
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.onboarding ? 'Choose where to sync' : 'Database'),
        automaticallyImplyLeading: !widget.onboarding,
        leading: widget.onboarding
            ? IconButton(
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => context.go('/onboarding'),
              )
            : null,
      ),
      body: ContentColumn(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
          children: [
            Text('Pick a database', style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              'The app connects to it directly, no server in between.',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            LayoutBuilder(
              builder: (context, box) {
                final cols = box.maxWidth >= 560 ? 3 : 2;
                return GridView(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  // A fixed height, not an aspect ratio: the tiles hold the
                  // same content at every width, and a ratio left them too
                  // short on narrow phones (an overflow at 430 pt wide).
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    mainAxisExtent: 120,
                  ),
                  children: [
                    for (final d in registry.descriptors)
                      _BackendTile(
                        key: ValueKey('backend-${d.id}'),
                        descriptor: d,
                        selected: d.id == _backendId,
                        onTap: _busy ? null : () => _switchBackend(d.id),
                      ),
                  ],
                );
              },
            ),
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(
                  child: Text(
                    descriptor.displayName,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                if (descriptor.id != 'memory')
                  TextButton.icon(
                    icon: const Icon(Icons.menu_book_outlined, size: 18),
                    label: const Text('Setup guide'),
                    onPressed: () => launchUrl(
                      Uri.parse(descriptor.docsUrl),
                      mode: LaunchMode.externalApplication,
                    ),
                  ),
              ],
            ),
            Text(descriptor.description, style: theme.textTheme.bodySmall),
            if (descriptor.id == SupabaseBackend.descriptorStatic.id &&
                ref.watch(supabaseOAuthClientProvider).$1.isNotEmpty) ...[
              const SizedBox(height: 16),
              _SupabaseSignInCard(
                onPressed: _busy ? null : _signInWithSupabase,
              ),
              const SizedBox(height: 20),
              Text(
                'Or connect a project yourself',
                style: theme.textTheme.titleSmall,
              ),
            ],
            if (descriptor.startSteps.isNotEmpty) ...[
              const SizedBox(height: 16),
              _StartCard(
                key: ValueKey('start-${descriptor.id}'),
                descriptor: descriptor,
              ),
            ],
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
                child: BackendForm(
                  key: ValueKey('form-$_backendId-$_formGen'),
                  descriptor: descriptor,
                  initialValues: _values,
                  onChanged: (v) => _values = v,
                ),
              ),
            ),
            if (descriptor.configSchema.isNotEmpty) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const ValueKey('test-connection'),
                onPressed: _busy ? null : _test,
                icon: _busy
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.network_check_rounded, size: 18),
                label: Text(_busy ? 'Checking…' : 'Check database'),
              ),
              if (_conn != null) ...[
                const SizedBox(height: 12),
                _Result(
                  ok: _conn!.ok,
                  title: _conn!.ok ? 'Connected' : 'Connection failed',
                  detail:
                      '${_conn!.message}${_conn!.latency != null ? ' · ${_conn!.latency!.inMilliseconds} ms' : ''}',
                ),
              ],
              if (_schema != null) ...[
                const SizedBox(height: 8),
                _Result(
                  ok: _schema!.ok,
                  title: _schema!.ok ? 'Schema ready' : 'Schema incomplete',
                  detail: _schema!.ok
                      ? 'All tables and collections found.'
                      : 'Missing: ${_schema!.missing.join(', ')}\n${_schema!.hint ?? ''}',
                  actions: [
                    if (_schema!.canCreate)
                      FilledButton.icon(
                        key: const ValueKey('auto-setup'),
                        icon: const Icon(Icons.auto_fix_high_rounded, size: 16),
                        label: const Text('Set up automatically'),
                        onPressed: _busy ? null : () => _create(_schema!),
                      ),
                    if (_schema!.consoleUrl != null)
                      FilledButton.tonalIcon(
                        key: const ValueKey('open-console'),
                        icon: const Icon(Icons.open_in_new_rounded, size: 16),
                        label: Text(_schema!.consoleLabel ?? 'Open console'),
                        onPressed: () => _openConsole(_schema!),
                      ),
                    if (_schema!.setupScript case final script?)
                      OutlinedButton.icon(
                        key: const ValueKey('copy-setup-sql'),
                        icon: const Icon(Icons.content_copy_rounded, size: 16),
                        label: Text(
                          _backendId == 'firestore'
                              ? 'Copy rules'
                              : 'Copy setup SQL',
                        ),
                        onPressed: () => _copySetup(script),
                      ),
                  ],
                ),
              ],
            ],
            if (descriptor.id != 'memory') ...[
              const SizedBox(height: 12),
              Card(
                child: SwitchRow(
                  key: const ValueKey('secure-new-group'),
                  icon: Icons.verified_user_rounded,
                  title: 'Encrypt and sign this group',
                  subtitle: _secure
                      ? 'Recommended. A random passphrase is generated and this device becomes the admin; other devices receive the key through pairing. Turn off only to join a group by typing a passphrase.'
                      : 'Off: clips are stored readable by the database and anyone with its credentials can pose as a device.',
                  value: _secure,
                  onChanged: (v) => setState(() => _secure = v),
                ),
              ),
            ],
            const SizedBox(height: 24),
            FilledButton.icon(
              key: const ValueKey('save-backend'),
              onPressed: _busy ? null : _save,
              icon: const Icon(Icons.check_rounded, size: 18),
              label: Text(widget.onboarding ? 'Start syncing' : 'Save'),
            ),
            if (widget.onboarding)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: TextButton(
                  onPressed: () async {
                    await ref
                        .read(settingsProvider.notifier)
                        .update(
                          (s) => s.copyWith(
                            backendId: 'memory',
                            backendValues: const {},
                            onboarded: true,
                          ),
                        );
                    if (context.mounted) context.go('/');
                  },
                  child: Text(
                    'Skip: keep history on this device only',
                    style: TextStyle(color: c.muted),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _BackendTile extends StatefulWidget {
  const _BackendTile({
    required this.descriptor,
    required this.selected,
    required this.onTap,
    super.key,
  });
  final BackendDescriptor descriptor;
  final bool selected;
  final VoidCallback? onTap;

  @override
  State<_BackendTile> createState() => _BackendTileState();
}

class _BackendTileState extends State<_BackendTile> {
  bool _hover = false;

  static IconData _iconFor(String id) => switch (id) {
    'supabase' => Icons.bolt_rounded,
    'pocketbase' => Icons.inventory_2_outlined,
    'couchdb' => Icons.weekend_outlined,
    'firestore' => Icons.local_fire_department_outlined,
    'mongodb' => Icons.eco_outlined,
    _ => Icons.phonelink_lock_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final d = widget.descriptor;
    final scheme = Theme.of(context).colorScheme;
    final c = context.colors;
    final sel = widget.selected;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Semantics(
        selected: sel,
        button: true,
        label: d.displayName,
        child: AnimatedContainer(
          duration: AppTokens.fast,
          decoration: BoxDecoration(
            color: sel
                ? scheme.primary.withValues(alpha: 0.08)
                : (_hover ? scheme.surfaceContainer : c.surfaceRaised),
            borderRadius: BorderRadius.circular(AppTokens.radiusLg),
            border: Border.all(
              color: sel ? scheme.primary : c.border,
              width: sel ? 1.5 : 1,
            ),
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(AppTokens.radiusLg),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        LeadingIcon(
                          icon: _iconFor(d.id),
                          color: sel ? scheme.primary : c.muted,
                          size: 32,
                        ),
                        const Spacer(),
                        if (sel)
                          Icon(
                            Icons.check_circle_rounded,
                            color: scheme.primary,
                            size: 20,
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(
                      d.displayName,
                      style: Theme.of(context).textTheme.titleSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      d.id == 'memory'
                          ? 'No sync'
                          : (d.supportsRealtime ? 'Realtime' : 'Polling'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: d.supportsRealtime && d.id != 'memory'
                            ? c.success
                            : c.muted,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Getting started for one database: the steps from nothing to a working
/// database, with a link to where it is created.
class _SupabaseSignInCard extends StatelessWidget {
  const _SupabaseSignInCard({required this.onPressed});
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Card(
      key: const ValueKey('supabase-sign-in-card'),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTokens.radiusLg),
        side: BorderSide(color: scheme.primary, width: 1.5),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.bolt_rounded, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Easiest: sign in with Supabase',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Nija creates a free project in your own Supabase account and '
              'sets it up: the tables, a private sync account, and sign-ups '
              'turned off for anyone else. Your clips go only to that '
              'project, and Nija gives back its access to your account when '
              'setup is done.',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              key: const ValueKey('supabase-sign-in'),
              onPressed: onPressed,
              icon: const Icon(Icons.login_rounded, size: 18),
              label: const Text('Sign in with Supabase'),
            ),
          ],
        ),
      ),
    );
  }
}

class _StartCard extends StatelessWidget {
  const _StartCard({required this.descriptor, super.key});
  final BackendDescriptor descriptor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final url = descriptor.startUrl;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Getting started', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            for (final (i, step) in descriptor.startSteps.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CircleAvatar(
                      radius: 11,
                      backgroundColor: scheme.primary.withValues(alpha: 0.12),
                      child: Text(
                        '${i + 1}',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.primary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(step, style: theme.textTheme.bodySmall),
                    ),
                  ],
                ),
              ),
            if (url != null)
              TextButton.icon(
                key: const ValueKey('start-link'),
                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                label: Text(descriptor.startLabel ?? 'Open'),
                onPressed: () => launchUrl(
                  Uri.parse(url),
                  mode: LaunchMode.externalApplication,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Asks for the admin login or token [check] needs to create the schema.
/// Returns the values entered; nothing is saved.
class _AdminDialog extends StatefulWidget {
  const _AdminDialog({required this.check, this.error});
  final SchemaCheck check;
  final String? error;

  @override
  State<_AdminDialog> createState() => _AdminDialogState();
}

class _AdminDialogState extends State<_AdminDialog> {
  late final Map<String, TextEditingController> _fields = {
    for (final f in widget.check.adminFields) f.key: TextEditingController(),
  };

  @override
  void dispose() {
    for (final c in _fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  bool get _ready => _fields.values.every((c) => c.text.trim().isNotEmpty);

  void _submit() => Navigator.pop(context, {
    for (final e in _fields.entries) e.key: e.value.text.trim(),
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final check = widget.check;
    final url = check.adminUrl;
    return AlertDialog(
      key: const ValueKey('admin-setup-dialog'),
      icon: const Icon(Icons.auto_fix_high_rounded),
      title: const Text('Set up the database'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (check.adminNote != null) Text(check.adminNote!),
              if (url != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    icon: const Icon(Icons.open_in_new_rounded, size: 16),
                    label: const Text('Create a token'),
                    onPressed: () => launchUrl(
                      Uri.parse(url),
                      mode: LaunchMode.externalApplication,
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              for (final f in check.adminFields) ...[
                TextField(
                  key: ValueKey('setup-${f.key}'),
                  controller: _fields[f.key],
                  obscureText: f.isSensitive,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: f.label,
                    hintText: f.placeholder,
                    helperText: f.help,
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _ready ? _submit() : null,
                ),
                const SizedBox(height: 12),
              ],
              if (widget.error != null)
                Text(
                  widget.error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              Text(
                'Used once for this setup and not stored.',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const ValueKey('setup-run'),
          onPressed: _ready ? _submit : null,
          child: const Text('Set up'),
        ),
      ],
    );
  }
}

class _Result extends StatelessWidget {
  const _Result({
    required this.ok,
    required this.title,
    required this.detail,
    this.actions = const [],
  });
  final bool ok;
  final String title;
  final String detail;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final c = context.colors;
    final color = ok ? c.success : scheme.error;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppTokens.radius),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            ok ? Icons.check_circle_rounded : Icons.error_rounded,
            color: color,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(
                    context,
                  ).textTheme.titleSmall?.copyWith(color: color),
                ),
                const SizedBox(height: 2),
                SelectableText(
                  detail,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (actions.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Wrap(spacing: 8, runSpacing: 8, children: actions),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
