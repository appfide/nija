// The database page walks a first-time user from an empty database to a
// working one: getting-started steps, a check before saving, and an
// automatic setup that asks for an admin token only when it must.
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nija/app/router.dart';
import 'package:nija/data/local/database.dart';
import 'package:nija/data/settings/app_settings.dart';
import 'package:nija/features/sync/sync_controller.dart';
import 'package:nija/providers.dart';
import 'package:nija/ui/app_theme.dart';
import 'package:nija_core/nija_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A database without tables until the right admin token sets it up.
class _EmptyDb extends MemoryBackend {
  _EmptyDb(this.state);
  final _State state;

  static const descriptorStatic = BackendDescriptor(
    id: 'emptydb',
    displayName: 'Empty database',
    description: 'in-memory, starts without tables',
    docsPath: 'docs/backends/memory.md',
    startSteps: ['Create the database.', 'Paste its address below.'],
    startUrl: 'https://example.com/new',
    startLabel: 'Create one',
    configSchema: <ConfigField>[
      ConfigField(key: 'url', label: 'URL', kind: ConfigFieldKind.url),
    ],
  );

  @override
  BackendDescriptor get descriptor => descriptorStatic;

  @override
  Future<SchemaCheck> verifySchema() async => state.created
      ? const SchemaCheck.ready()
      : const SchemaCheck(
          ok: false,
          missing: ['table clips'],
          canCreate: true,
          adminFields: [
            ConfigField(
              key: 'token',
              label: 'Access token',
              kind: ConfigFieldKind.secret,
            ),
          ],
          adminNote: 'The key cannot create tables.',
        );

  @override
  Future<void> createSchema({Map<String, String> admin = const {}}) async {
    state.attempts.add(Map.of(admin));
    if (admin['token'] != 'good') {
      throw BackendException(
        admin.isEmpty ? 'Needs a token.' : 'Token refused.',
        isAuth: true,
      );
    }
    state.created = true;
  }
}

class _State {
  bool created = false;
  final attempts = <Map<String, String>>[];
}

void main() {
  testWidgets('steps, check before save, and setup with an admin token', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1000, 2400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final state = _State();
    final container = (await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final registry = BackendRegistry.builtIn()
        ..register(_EmptyDb.descriptorStatic, () => _EmptyDb(state));
      final db = AppDatabase.withExecutor(NativeDatabase.memory());
      addTearDown(db.close);
      const seed = AppSettings(
        deviceId: 'me',
        deviceName: 'Me',
        onboarded: true,
        backendId: 'emptydb',
        backendValues: {'url': 'https://db.example.com'},
      );
      final c = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          databaseProvider.overrideWithValue(db),
          backendRegistryProvider.overrideWithValue(registry),
          settingsProvider.overrideWith(() => SeededSettings(seed)),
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

    expect(find.text('Getting started'), findsOneWidget);
    expect(find.text('Create the database.'), findsOneWidget);
    expect(find.byKey(const ValueKey('start-link')), findsOneWidget);

    // Saving checks first, and offers to set it up instead.
    await tester.tap(find.byKey(const ValueKey('save-backend')));
    await settle();
    expect(find.byKey(const ValueKey('save-not-ready')), findsOneWidget);
    expect(find.textContaining('table clips'), findsWidgets);
    await tester.tap(find.text('Set it up'));
    await settle();

    // The saved key is tried first; the token is asked for only after.
    await tester.tap(find.byKey(const ValueKey('auto-setup')));
    await settle();
    expect(state.attempts, [<String, String>{}]);
    expect(find.byKey(const ValueKey('admin-setup-dialog')), findsOneWidget);
    expect(find.text('The key cannot create tables.'), findsOneWidget);

    // A wrong token keeps the dialog open with the reason.
    await tester.enterText(find.byKey(const ValueKey('setup-token')), 'bad');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('setup-run')));
    await settle();
    expect(find.text('Token refused.'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('setup-token')), 'good');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('setup-run')));
    await settle();
    expect(state.created, isTrue);
    expect(find.text('Schema ready'), findsOneWidget);

    // Ready now: saving goes straight through.
    await tester.tap(find.byKey(const ValueKey('save-backend')));
    await settle();
    expect(find.byKey(const ValueKey('save-not-ready')), findsNothing);
    // Saving secures the group (Argon2 in an isolate); wait for it, since
    // a slow machine may still be busy when settle() returns.
    final sync = container.read(syncControllerProvider.notifier);
    for (var i = 0; i < 200 && sync.adminFingerprint == null; i++) {
      await settle();
    }
    await settle();
    expect(container.read(settingsProvider).backendId, 'emptydb');
    // Nothing the user typed into the setup dialog is kept.
    expect(
      container.read(settingsProvider).backendValues.values,
      isNot(contains('good')),
    );

    await tester.pumpWidget(const SizedBox());
    // Let the engine finish starting in real time, then tear it down.
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      container.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pump(const Duration(minutes: 5));
  });
}
