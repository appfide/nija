@Tags(['live'])
library;

import 'dart:io';

import 'package:nija_core/nija_core.dart';
import 'package:test/test.dart';

/// Creates the schema on an empty real database, the way *Set up
/// automatically* does in the app, and checks it. Skipped unless the env
/// vars of `live_backends_test.dart` are set; values the saved
/// credentials lack come from `NIJA_TEST_<BACKEND>_ADMIN_<KEY>`, e.g.
///
/// ```sh
/// NIJA_TEST_POCKETBASE_URL=http://127.0.0.1:8090 \
/// NIJA_TEST_POCKETBASE_IDENTITY=me@example.com \
/// NIJA_TEST_POCKETBASE_PASSWORD=... \
/// NIJA_TEST_POCKETBASE_ADMIN_IDENTITY=admin@example.com \
/// NIJA_TEST_POCKETBASE_ADMIN_PASSWORD=... dart test -t live
/// ```
///
/// Run it before live_backends_test.dart on a fresh database.
void main() {
  final env = Platform.environment;
  final registry = BackendRegistry.builtIn();

  for (final d in registry.descriptors) {
    if (d.id == MemoryBackend.descriptorStatic.id) continue;
    final prefix = 'NIJA_TEST_${d.id.toUpperCase()}_';
    final values = <String, String>{};
    final admin = <String, String>{};
    for (final e in env.entries) {
      if (!e.key.startsWith(prefix)) continue;
      final key = e.key.substring(prefix.length).toLowerCase();
      if (key.startsWith('admin_')) {
        admin[key.substring(6)] = e.value;
      } else {
        values[key] = e.value;
      }
    }
    final ready = d.configSchema
        .where((f) => f.required && f.defaultValue == null)
        .every((f) => values.containsKey(f.key));
    test(
      '${d.id} sets up its own schema',
      () async {
        final b = registry.create(d.id);
        await b.connect(BackendConfig(backendId: d.id, values: values));
        try {
          final before = await b.verifySchema();
          if (before.ok) {
            markTestSkipped('${d.id} schema already exists');
            return;
          }
          expect(before.canCreate, isTrue);
          try {
            await b.createSchema();
          } on BackendException catch (e) {
            expect(e.isAuth, isTrue, reason: e.message);
            expect(before.adminFields, isNotEmpty);
            await b.createSchema(admin: admin);
          }
          expect((await b.verifySchema()).ok, isTrue);
          // Running it again changes nothing and does not fail.
          await b.createSchema(admin: admin);
          expect((await b.verifySchema()).ok, isTrue);
        } finally {
          await b.dispose();
        }
      },
      skip: ready ? false : 'set $prefix* to run',
    );
  }
}
