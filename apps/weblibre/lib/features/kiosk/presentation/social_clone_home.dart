/*
 * This file is part of Social Clone
 * (see https://github.com/fnjlabs-arch/Social-Clone).
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU Affero General Public License as
 * published by the Free Software Foundation, either version 3 of the
 * License, or (at your option) any later version.
 */

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../core/filesystem.dart';
import '../../../domain/entities/profile.dart';
import '../../geckoview/domain/providers/selected_tab.dart';
import '../../geckoview/domain/providers/tab_session.dart';
import '../../geckoview/domain/providers/tab_state.dart';
import '../../geckoview/domain/repositories/tab.dart';
import '../../geckoview/features/tabs/data/entities/tab_mode.dart';
import '../../license/domain/license_code.dart';
import '../../geckoview/features/browser/domain/services/browser_data.dart';
import '../../license/domain/license_repository.dart';
import '../../pro_account/pro_account.dart';
import '../../user/domain/presentation/utils/profile_switch_handler.dart';
import '../../user/data/models/general_settings.dart';
import '../../user/domain/repositories/profile.dart';
import '../domain/allowlist.dart';
import '../domain/app_variant.dart';
import '../domain/kiosk_home_level.dart';
import 'brand_icons.dart';

/// Social Clone home — the profiles door that never closes.
///
/// Two levels (see [KioskHomeLevel]): the profiles list, where
/// profiles are created and switched, and one profile's home with its
/// two big app buttons. Android Back walks the same staircase in
/// reverse: site → profile home → profiles list.
class SocialCloneHome extends HookConsumerWidget {
  const SocialCloneHome({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final inProfileHome = ref.watch(kioskHomeLevelProvider);

    return inProfileHome ? const _ProfileHome() : const _ProfilesList();
  }
}

/// Level 1: the profiles list — the biggest, clearest thing in the app.
class _ProfilesList extends HookConsumerWidget {
  const _ProfilesList();

  /// Proxy status line for a Pro profile card; null outside Pro.
  ({String text, bool warning})? _proxyBadge(
    ProSession? session,
    String profileName,
  ) {
    if (!appVariant.isPro || session == null) return null;
    final pair = proPairIndex(profileName);
    if (pair == null) return null;
    final proxy = session.proxyForPair(pair);
    if (proxy == null) {
      return (text: 'No proxy assigned', warning: true);
    }
    return (
      text: 'Proxy $pair · ${proxy.displayLabel} (${proxy.protocol})',
      warning: false,
    );
  }

  Future<void> _addProfile(BuildContext context, WidgetRef ref) async {
    final repository = ref.read(profileRepositoryProvider.notifier);

    try {
      final existing = await ref.read(profileRepositoryProvider.future);

      // Smallest free "Profile N" name, so deletions never produce
      // two profiles with the same label.
      final names = existing.map((profile) => profile.name).toSet();
      var number = 1;
      while (names.contains('Profile $number')) {
        number++;
      }

      final created = await repository.createProfile(
        name: 'Profile $number',
      );

      if (!context.mounted) return;

      // Straight into the new profile (arms the restart the switch
      // needs, with the usual confirmation).
      await handleSwitchProfile(context, ref, created);
    } on ProfileLimitReachedException catch (e) {
      if (!context.mounted) return;

      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Profile limit reached'),
          content: Text(
            'This free app supports up to ${e.maxProfiles} profiles.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('OK'),
            ),
          ],
        ),
      );
    } catch (_) {
      if (!context.mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not create a profile. Please try again.'),
        ),
      );
    }
  }

  /// Rename a profile (e.g. to the account's own id/handle). The name
  /// lives in the profile's metadata only — the profile directory is
  /// keyed by uuid — so renaming needs no restart and loses no data.
  /// Empty and duplicate names are rejected in the dialog.
  Future<void> _renameProfile(
    BuildContext context,
    WidgetRef ref,
    Profile profile,
  ) async {
    final controller = TextEditingController(text: profile.name);
    final newName = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename profile'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Profile name',
            hintText: 'e.g. your account id',
          ),
          onSubmitted: (value) => Navigator.of(context).pop(value.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (newName == null || newName.isEmpty || newName == profile.name) return;
    if (!context.mounted) return;

    try {
      final existing = await ref.read(profileRepositoryProvider.future);
      if (existing.any(
        (other) =>
            other.uuidValue != profile.uuidValue && other.name == newName,
      )) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Another profile already has that name.'),
          ),
        );
        return;
      }
      await ref
          .read(profileRepositoryProvider.notifier)
          .updateProfileMetadata(profile.copyWith.name(newName));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not rename the profile. Please try again.'),
        ),
      );
    }
  }

  /// Clear one Pro profile (Qasim, 28 Dec 2026): the active profile
  /// has its browsing data wiped in place; another profile is
  /// deleted and recreated empty by the Pro setup on restart.
  Future<void> _clearProfile(
    BuildContext context,
    WidgetRef ref,
    Profile profile,
  ) async {
    final isActive = profile.uuidValue == filesystem.selectedProfile;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.delete_sweep, size: 36),
        title: Text('Clear ${profile.name}?'),
        content: Text(
          'All logins, cookies and history in ${profile.name} will '
          'be removed. The profile itself stays.'
          '${isActive ? '' : '\n\nThe app will restart to clear it.'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Clear profile'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      if (isActive) {
        await ref
            .read(browserDataServiceProvider.notifier)
            .deleteData(DeleteBrowsingDataType.values.toSet());
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${profile.name} cleared.')),
        );
      } else {
        final queued = await ref
            .read(profileRepositoryProvider.notifier)
            .deleteProfile(profile.uuidValue.uuid);
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              queued
                  ? 'Clearing ${profile.name} — app restarting…'
                  : 'Could not clear ${profile.name}.',
            ),
          ),
        );
      }
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not clear ${profile.name}.')),
      );
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final profiles = ref.watch(profileRepositoryProvider);
    // Free cap: 10 profiles for everyone, no license needed.
    final maxProfiles =
        ref.watch(licenseRepositoryProvider).value?.tier.maxProfiles ??
        LicenseTier.ten.maxProfiles;
    final activeProfile = filesystem.selectedProfile;
    final proSession = appVariant.isPro
        ? ref.watch(proAuthProvider).value?.session
        : null;

    return Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(32, 24, 32, 8),
              child: Column(
                children: [
                  Image.asset('assets/icon/icon.png', width: 72, height: 72),
                  const SizedBox(height: 12),
                  Text(
                    appVariant.displayName,
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Choose a profile',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (proSession != null) ...[
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.verified_user,
                          size: 18,
                          color: theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '${proSession.username} · expires '
                            '${proSession.expires}'
                            '${proSession.daysLeft == null ? '' : proSession.daysLeft! < 0 ? ' · expired' : proSession.daysLeft == 0 ? ' · expires today' : ' · ${proSession.daysLeft} days left'}'
                            ' · Balance: ${proSession.balanceLabel}'
                            '${proSession.offline ? ' · offline' : ''}',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Refresh account',
                          icon: const Icon(Icons.refresh),
                          onPressed: () async {
                            try {
                              final session = await ref
                                  .read(proAuthProvider.notifier)
                                  .refresh();
                              await applyProProxyForActiveProfile(
                                ref,
                                session,
                              );
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    'Refreshed · expires '
                                    '${session.expires} · '
                                    'Balance: ${session.balanceLabel}',
                                  ),
                                ),
                              );
                            } on ProLoginException catch (e) {
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(e.message)),
                              );
                            }
                          },
                        ),
                        IconButton(
                          tooltip: 'WhatsApp support',
                          icon: const Icon(Icons.support_agent),
                          onPressed: () =>
                              openProWhatsAppSupport(context),
                        ),
                        TextButton.icon(
                          onPressed: () => ref
                              .read(proAuthProvider.notifier)
                              .logout(ref),
                          icon: const Icon(Icons.logout, size: 18),
                          label: const Text('Logout'),
                        ),
                      ],
                    ),
                  ],
                  profiles.maybeWhen(
                      data: (list) => Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '${list.length} of $maxProfiles profiles used',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      orElse: () => const SizedBox.shrink(),
                    ),
                ],
              ),
            ),
            Expanded(
              child: profiles.when(
                data: (list) {
                  // Pro: fixed order Facebook 1-5, then TikTok 1-5.
                  final ordered = appVariant.isPro
                      ? [
                          for (final name in proProfileNames)
                            ...list.where((p) => p.name == name),
                          ...list.where(
                            (p) => !proProfileNames.contains(p.name),
                          ),
                        ]
                      : list;
                  return ListView(
                  padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
                  children: [
                    for (final profile in ordered)
                      _ProfileCard(
                        profile: profile,
                        isActive: profile.uuidValue == activeProfile,
                        // Pro profile names carry the platform + proxy
                        // pair, so renaming is disabled there.
                        onRename: appVariant.isPro
                            ? null
                            : () => _renameProfile(context, ref, profile),
                        proxyBadge: _proxyBadge(proSession, profile.name),
                        onClear: appVariant.isPro
                            ? () => _clearProfile(context, ref, profile)
                            : null,
                        onCheckIp: appVariant.isPro &&
                                proSession != null &&
                                proPairIndex(profile.name) != null
                            ? () {
                                final pair = proPairIndex(profile.name)!;
                                showProIpCheck(
                                  context,
                                  profileName: profile.name,
                                  pairIndex: pair,
                                  proxy: proSession.proxyForPair(pair),
                                );
                              }
                            : null,
                        onTap: () async {
                          final pair = proPairIndex(profile.name);
                          if (appVariant.isPro &&
                              proSession != null &&
                              pair != null &&
                              proSession.proxyForPair(pair) == null) {
                            final open = await confirmOpenWithoutProxy(
                              context,
                              profile.name,
                            );
                            if (!open || !context.mounted) return;
                          }
                          if (profile.uuidValue == activeProfile) {
                            ref
                                .read(kioskHomeLevelProvider.notifier)
                                .enterProfileHome();
                          } else {
                            handleSwitchProfile(context, ref, profile);
                          }
                        },
                      ),
                    if (!appVariant.isPro) const SizedBox(height: 8),
                    if (!appVariant.isPro)
                      SizedBox(
                        height: 64,
                        child: FilledButton.icon(
                          onPressed: () => _addProfile(context, ref),
                          icon: const Icon(Icons.add, size: 28),
                          label: const Text(
                            'Add Profile',
                            style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                  ],
                  );
                },
                loading: () =>
                    const Center(child: CircularProgressIndicator()),
                error: (_, _) => Center(
                  child: Text(
                    'Could not load profiles.',
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                'Powered by SadSha',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProfileCard extends StatelessWidget {
  final Profile profile;
  final bool isActive;
  final VoidCallback onTap;
  final VoidCallback? onRename;
  final ({String text, bool warning})? proxyBadge;
  final VoidCallback? onCheckIp;
  final VoidCallback? onClear;

  const _ProfileCard({
    required this.profile,
    required this.isActive,
    required this.onTap,
    required this.onRename,
    this.proxyBadge,
    this.onCheckIp,
    this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final initial = profile.name.isEmpty
        ? '?'
        : profile.name.substring(0, 1).toUpperCase();

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 26,
                  backgroundColor: isActive
                      ? theme.colorScheme.primary
                      : theme.colorScheme.surfaceContainerHighest,
                  foregroundColor: isActive
                      ? theme.colorScheme.onPrimary
                      : theme.colorScheme.onSurfaceVariant,
                  child: Text(
                    initial,
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        profile.name,
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        isActive ? 'Current profile' : 'Tap to open',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: isActive
                              ? theme.colorScheme.primary
                              : theme.colorScheme.onSurfaceVariant,
                          fontWeight: isActive ? FontWeight.w600 : null,
                        ),
                      ),
                      if (proxyBadge != null) ...[
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Icon(
                              proxyBadge!.warning
                                  ? Icons.warning_amber_rounded
                                  : Icons.vpn_lock,
                              size: 16,
                              color: proxyBadge!.warning
                                  ? theme.colorScheme.error
                                  : theme.colorScheme.primary,
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                proxyBadge!.text,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: proxyBadge!.warning
                                      ? theme.colorScheme.error
                                      : theme.colorScheme.onSurfaceVariant,
                                  fontWeight: proxyBadge!.warning
                                      ? FontWeight.bold
                                      : null,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                if (onCheckIp != null)
                  OutlinedButton.icon(
                    onPressed: onCheckIp,
                    icon: const Icon(Icons.public, size: 18),
                    label: const Text('Check IP'),
                  ),
                if (onClear != null)
                  IconButton(
                    onPressed: onClear,
                    icon: const Icon(Icons.delete_sweep),
                    tooltip: 'Clear profile',
                  ),
                if (onRename != null)
                  IconButton(
                    onPressed: onRename,
                    icon: const Icon(Icons.edit),
                    tooltip: 'Rename profile',
                  ),
                Icon(
                  isActive ? Icons.check_circle : Icons.chevron_right,
                  color: isActive
                      ? theme.colorScheme.primary
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Level 2: one profile's home — its name and the platform button
/// for this split app (TikTok-only or Facebook-only).
class _ProfileHome extends HookConsumerWidget {
  const _ProfileHome();

  Future<void> _open(
    WidgetRef ref, {
    required String homeUrl,
    required bool Function(String host) siteMatches,
  }) async {
    final tabRepository = ref.read(tabRepositoryProvider.notifier);

    // Resume this profile's existing tab for the site instead of
    // piling up a new one per tap — invisible duplicate tabs are pure
    // memory pressure on the budget phones this app targets. Extra
    // copies left over from earlier sessions are closed.
    final existing = <String>[];
    for (final entry in ref.read(tabStatesProvider).entries) {
      if (siteMatches(entry.value.url.host.toLowerCase())) {
        existing.add(entry.key);
      }
    }

    if (existing.isNotEmpty) {
      for (final extra in existing.skip(1)) {
        await tabRepository.closeTab(extra);
      }
      // Re-tapping the app whose tab is already selected is a refresh:
      // a tab left half-loaded by a stalled network stays dead forever
      // if it is only re-selected, so reload it instead. Tab switches
      // (a different tab is selected) still just resume, as before.
      final wasAlreadySelected =
          ref.read(selectedTabProvider) == existing.first;
      await tabRepository.selectTab(existing.first);
      if (wasAlreadySelected) {
        await ref
            .read(tabSessionProvider(tabId: existing.first).notifier)
            .reload();
      }
      return;
    }

    await tabRepository.addTab(
      url: Uri.parse(homeUrl),
      tabMode: TabMode.regular,
      selectTab: true,
      // Back at the site's root returns here, to the profile home —
      // the tab is kept, nothing is closed or asked.
      onBackBehavior: const ReturnToBrowserHomeTabBackBehavior(),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final profiles = ref.watch(profileRepositoryProvider).value;
    final active = profiles?.firstWhereOrNull(
      (profile) => profile.uuidValue == filesystem.selectedProfile,
    );

    // Pro: a Facebook profile shows only Facebook, a TikTok profile
    // only TikTok, and the pair's proxy status sits under the name.
    final proSession = appVariant.isPro
        ? ref.watch(proAuthProvider).value?.session
        : null;
    final pair = active == null ? null : proPairIndex(active.name);
    final pairProxy = (proSession != null && pair != null)
        ? proSession.proxyForPair(pair)
        : null;
    final showTikTok = appVariant.isPro && active != null
        ? proIsTikTok(active.name)
        : appVariant.showsTikTok;
    final showFacebook = appVariant.isPro && active != null
        ? !proIsTikTok(active.name)
        : appVariant.showsFacebook;

    Future<void> openGuarded(
      String homeUrl,
      bool Function(String host) siteMatches,
    ) async {
      if (appVariant.isPro && proSession != null && pairProxy == null) {
        final open = await confirmOpenWithoutProxy(
          context,
          active?.name ?? 'This profile',
        );
        if (!open) return;
      }
      await _open(ref, homeUrl: homeUrl, siteMatches: siteMatches);
    }

    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => ref
                    .read(kioskHomeLevelProvider.notifier)
                    .exitToProfiles(),
                icon: const Icon(Icons.arrow_back),
                label: const Text('All profiles'),
              ),
            ),
            const SizedBox(height: 8),
            Center(
              child: Image.asset('assets/icon/icon.png', width: 72, height: 72),
            ),
            const SizedBox(height: 12),
            Text(
              active?.name ?? 'My Profile',
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Choose an app to continue',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (appVariant.isPro && proSession != null) ...[
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    pairProxy == null
                        ? Icons.warning_amber_rounded
                        : Icons.vpn_lock,
                    size: 18,
                    color: pairProxy == null
                        ? theme.colorScheme.error
                        : theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      pairProxy == null
                          ? 'No proxy assigned — direct connection'
                          : 'Proxy $pair · ${pairProxy.displayLabel} '
                                '(${pairProxy.protocol})',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: pairProxy == null
                            ? theme.colorScheme.error
                            : theme.colorScheme.onSurfaceVariant,
                        fontWeight: pairProxy == null
                            ? FontWeight.bold
                            : null,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            if (appVariant.isPro && proSession != null && pair != null) ...[
              const SizedBox(height: 16),
              Center(
                child: OutlinedButton.icon(
                  onPressed: () => showProIpCheck(
                    context,
                    profileName: active?.name ?? 'This profile',
                    pairIndex: pair,
                    proxy: pairProxy,
                  ),
                  icon: const Icon(Icons.public),
                  label: const Text('Check IP'),
                ),
              ),
            ],
            const SizedBox(height: 36),
            if (showTikTok)
              _AppButton(
              label: 'TikTok',
              // TikTok brand-ish: near-black with cyan accent
              background: const Color(0xFF111111),
              foreground: Colors.white,
              accent: const Color(0xFF25F4EE),
              leading: const TikTokMark(size: 28),
              onTap: () => openGuarded(
                tiktokHomeUrl,
                (host) =>
                    host == 'tiktok.com' || host.endsWith('.tiktok.com'),
              ),
            ),
            if (showTikTok && showFacebook) const SizedBox(height: 16),
            if (showFacebook)
              _AppButton(
              label: 'Facebook',
              background: facebookBrandColor,
              foreground: Colors.white,
              accent: Colors.white,
              leading: const FacebookBadge(size: 36),
              onTap: () => openGuarded(
                facebookHomeUrl,
                (host) =>
                    host == 'facebook.com' || host.endsWith('.facebook.com'),
              ),
            ),
            const SizedBox(height: 36),
            Text(
              'Powered by SadSha',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }
}

class _AppButton extends StatelessWidget {
  final String label;
  final Color background;
  final Color foreground;
  final Color accent;
  final Widget leading;
  final VoidCallback onTap;

  const _AppButton({
    required this.label,
    required this.background,
    required this.foreground,
    required this.accent,
    required this.leading,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: 64,
      child: FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: background,
          foregroundColor: foreground,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: accent.withValues(alpha: 0.5), width: 1.5),
          ),
        ),
        onPressed: onTap,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            leading,
            const SizedBox(width: 12),
            Text(
              label,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
          ],
        ),
      ),
    );
  }
}
