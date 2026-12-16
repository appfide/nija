import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:nija/features/supabase/oauth_transport.dart';
import 'package:nija/ui/app_theme.dart';
import 'package:nija/ui/widgets/brand_mark.dart';
import 'package:nija/ui/widgets/section_card.dart';

/// First-run welcome.
class OnboardingPage extends StatelessWidget {
  /// Creates the page.
  const OnboardingPage({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final c = context.colors;
    return Scaffold(
      body: Stack(
        children: [
          Positioned(
            top: -120,
            right: -80,
            child: IgnorePointer(
              child: Container(
                width: 360,
                height: 360,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      scheme.primary.withValues(alpha: 0.18),
                      scheme.primary.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: ContentColumn(
              maxWidth: 520,
              child: Column(
                children: [
                  // The welcome scrolls on a short screen; the two buttons
                  // stay in view.
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, box) => SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(28, 28, 28, 12),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: (box.maxHeight - 40).clamp(
                              0,
                              double.infinity,
                            ),
                          ),
                          child: IntrinsicHeight(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                const Spacer(),
                                const Align(
                                  alignment: Alignment.centerLeft,
                                  child: BrandMark(size: 64),
                                ),
                                const SizedBox(height: 24),
                                Text(
                                  'Your clipboard,\neverywhere you work.',
                                  style: theme.textTheme.headlineMedium,
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  'Nija keeps history across macOS, Windows, Linux, Android and iOS, '
                                  'synced through a database you own. No accounts, no middleman.',
                                  style: theme.textTheme.bodyLarge?.copyWith(
                                    color: c.muted,
                                  ),
                                ),
                                const SizedBox(height: 20),
                                const _Point(
                                  Icons.lock_rounded,
                                  'End-to-end encryption',
                                  'Optional. The database only ever sees ciphertext.',
                                ),
                                const _Point(
                                  Icons.code_rounded,
                                  'Open source',
                                  'MIT licensed: github.com/appfide/nija',
                                ),
                                const SizedBox(height: 20),
                                const _HowTo(),
                                const Spacer(),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(28, 4, 28, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        FilledButton.icon(
                          key: const ValueKey('onboarding-next'),
                          onPressed: () => context.go('/onboarding/backend'),
                          icon: const Icon(
                            Icons.arrow_forward_rounded,
                            size: 18,
                          ),
                          label: const Text('Choose a database'),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          key: const ValueKey('onboarding-join'),
                          onPressed: () => context.go('/onboarding/join'),
                          icon: const Icon(
                            Icons.qr_code_scanner_rounded,
                            size: 18,
                          ),
                          label: const Text('Already set up? Join with a code'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The three steps from install to sync, so a first run knows what it is
/// about to need.
class _HowTo extends StatelessWidget {
  const _HowTo();

  static const _manual = [
    'Create a free database you own. Supabase takes about two minutes; PocketBase, CouchDB, Firestore and MongoDB work too.',
    'Paste its address and key on the next screen. Nija checks it and sets up the tables for you.',
  ];

  static const _signIn = [
    'Sign in with Supabase on the next screen. Nija creates a free database in your own account and sets it up; nothing to copy or paste.',
    'Prefer your own server? PocketBase, CouchDB, Firestore and MongoDB work too, on the same screen.',
  ];

  static const _devices =
      'Add your other devices: on this one open Settings → Devices → Add a device, and on the other install Nija and tap Join with a code.';

  static List<String> get _steps => [
    ...SupabaseOAuthConfig.available ? _signIn : _manual,
    _devices,
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Card(
      key: const ValueKey('onboarding-howto'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('How to start', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            for (final (i, step) in _steps.indexed)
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
          ],
        ),
      ),
    );
  }
}

class _Point extends StatelessWidget {
  const _Point(this.icon, this.title, this.text);
  final IconData icon;
  final String title;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LeadingIcon(icon: icon, color: theme.colorScheme.primary),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.titleSmall),
                const SizedBox(height: 2),
                Text(text, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
