/*
 * This file is part of Social Clone
 * (see https://github.com/fnjlabs-arch/Social-Clone).
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU Affero General Public License as
 * published by the Free Software Foundation, either version 3 of the
 * License, or (at your option) any later version.
 */

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_singbox_proxy/flutter_singbox_proxy.dart';
import 'package:flutter_mozilla_components/flutter_mozilla_components.dart'
    show GeckoPrefService;
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../../core/filesystem.dart';
import '../../core/logger.dart';
import '../../domain/entities/profile.dart';
import '../kiosk/domain/app_variant.dart';
import '../proxy/data/forms/singbox_form_specs.dart';
import '../proxy/data/proxy_connection.dart';
import '../proxy/domain/repositories/singbox_proxy_credentials.dart';
import '../proxy/domain/repositories/singbox_proxy_profiles.dart';
import '../proxy/domain/repositories/singbox_proxy_runtime.dart';
import '../user/data/models/proxy_routing_settings.dart';
import '../user/domain/repositories/profile.dart';
import '../user/domain/repositories/proxy_routing_settings.dart';

/// Social Clone Pro account + proxy wiring (Qasim, 27 Dec 2026).
///
/// One combined app: 5 Facebook + 5 TikTok profiles. The user signs in
/// with the proxy-dashboard account; the dashboard returns up to 5
/// proxies and pair i (Facebook i + TikTok i) runs through proxy i.
///
/// Only active in the `pro` build (`--dart-define=APP_VARIANT=pro`);
/// the free split/combined builds never touch this code path.
const proDashboardLoginUrl =
    'https://proxy-dashboard.qs62765.workers.dev/api/login';

/// WhatsApp support number (international, digits only, e.g.
/// '923001234567'). Empty until Qasim gives the support number —
/// the button then explains support is coming soon instead of
/// opening a wrong chat. Never put another business's number here.
const proSupportWhatsAppNumber = '';

/// Opens WhatsApp support, or explains it is not set up yet.
Future<void> openProWhatsAppSupport(BuildContext context) async {
  if (proSupportWhatsAppNumber.isEmpty) {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.support_agent, size: 36),
        title: const Text('WhatsApp Support'),
        content: const Text(
          'Support number will be added soon. '
          'Please contact the person you bought this account from.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
    return;
  }
  await launchUrl(
    Uri.parse('https://wa.me/$proSupportWhatsAppNumber'),
    mode: LaunchMode.externalApplication,
  );
}

const _sessionKey = 'social_clone_pro_session_v1';

/// The fixed profile set, in display order. Pair index is 1-based:
/// Facebook i and TikTok i share proxy i.
const proProfileNames = <String>[
  'Facebook 1',
  'Facebook 2',
  'Facebook 3',
  'Facebook 4',
  'Facebook 5',
  'TikTok 1',
  'TikTok 2',
  'TikTok 3',
  'TikTok 4',
  'TikTok 5',
];

/// Pair index (1-5) for a Pro profile name, or null for any other name.
int? proPairIndex(String profileName) {
  final match = RegExp(r'^(Facebook|TikTok) ([1-5])$').firstMatch(profileName);
  if (match == null) return null;
  return int.parse(match.group(2)!);
}

/// True when [profileName] is one of the TikTok profiles.
bool proIsTikTok(String profileName) => profileName.startsWith('TikTok ');

/// One proxy as returned by the dashboard login API.
class ProProxy {
  final String label;
  final String host;
  final int port;
  final String username;
  final String password;

  /// Raw protocol from the dashboard, e.g. `socks5` or `http`.
  final String protocol;

  const ProProxy({
    required this.label,
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    required this.protocol,
  });

  factory ProProxy.fromJson(Map<String, dynamic> json) {
    return ProProxy(
      label: (json['label'] as String?)?.trim() ?? '',
      host: (json['host'] as String?)?.trim() ?? '',
      port: json['port'] is int
          ? json['port'] as int
          : int.tryParse('${json['port']}') ?? 0,
      username: (json['username'] as String?) ?? '',
      password: (json['password'] as String?) ?? '',
      protocol: ((json['protocol'] as String?) ?? 'socks5')
          .trim()
          .toLowerCase(),
    );
  }

  Map<String, dynamic> toJson() => {
    'label': label,
    'host': host,
    'port': port,
    'username': username,
    'password': password,
    'protocol': protocol,
  };

  bool get isUsable => host.isNotEmpty && port > 0 && port <= 65535;

  /// sing-box profile type for this proxy, or null when the protocol
  /// is one sing-box cannot speak here.
  SingboxProxyProfileType? get singboxType => switch (protocol) {
    'socks5' || 'socks' || 'socks4' || 'socks4a' => SingboxProxyProfileType.socks,
    'http' || 'https' => SingboxProxyProfileType.http,
    _ => null,
  };

  String get displayLabel => label.isNotEmpty ? label : host;
}

/// A signed-in dashboard account.
class ProSession {
  final String username;

  /// Expiry date as the dashboard reports it (`YYYY-MM-DD`).
  final String expires;

  /// Account balance as the dashboard reports it (renewal payments
  /// the admin added), shown so the user can see a renew landed.
  final num balance;
  final List<ProProxy> proxies;

  /// True when this session came from the local cache because the
  /// dashboard could not be reached at startup (still within expiry).
  final bool offline;

  const ProSession({
    required this.username,
    required this.expires,
    required this.proxies,
    this.balance = 0,
    this.offline = false,
  });

  /// Whole days left until expiry (0 = expires today, negative =
  /// already expired), or null when no expiry is known.
  int? get daysLeft {
    final expiry = DateTime.tryParse(expires);
    if (expiry == null) return null;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return DateTime(expiry.year, expiry.month, expiry.day)
        .difference(today)
        .inDays;
  }

  String get balanceLabel =>
      balance % 1 == 0 ? '${balance.toInt()}' : balance.toStringAsFixed(2);

  /// Proxy for pair [pairIndex] (1-based), or null when the account
  /// has fewer proxies than pairs.
  ProProxy? proxyForPair(int pairIndex) {
    if (pairIndex < 1 || pairIndex > proxies.length) return null;
    final proxy = proxies[pairIndex - 1];
    return proxy.isUsable && proxy.singboxType != null ? proxy : null;
  }
}

class ProAuthState {
  final ProSession? session;

  /// Message to show on the sign-in screen (expired, disabled, …).
  final String? message;

  const ProAuthState({this.session, this.message});
}

/// Login failure with a user-readable [message].
class ProLoginException implements Exception {
  final String message;
  const ProLoginException(this.message);
  @override
  String toString() => message;
}

Future<ProSession> _dashboardLogin(String username, String password) async {
  final http.Response response;
  try {
    response = await http
        .post(
          Uri.parse(proDashboardLoginUrl),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'username': username, 'password': password}),
        )
        .timeout(const Duration(seconds: 20));
  } catch (_) {
    throw const ProLoginException(
      'Could not reach the server. Check your internet and try again.',
    );
  }

  Map<String, dynamic> body;
  try {
    final decoded = jsonDecode(response.body);
    body = decoded is Map<String, dynamic> ? decoded : const {};
  } catch (_) {
    body = const {};
  }

  if (response.statusCode == 200 && body['ok'] == true) {
    final rawProxies = body['proxies'];
    return ProSession(
      username: (body['username'] as String?) ?? username,
      expires: (body['expires'] as String?) ?? '',
      balance: body['balance'] is num
          ? body['balance'] as num
          : num.tryParse('${body['balance']}') ?? 0,
      proxies: [
        if (rawProxies is List)
          for (final entry in rawProxies)
            if (entry is Map<String, dynamic> && entry['active'] != false)
              ProProxy.fromJson(entry),
      ],
    );
  }

  final error = (body['error'] as String?)?.trim();
  throw ProLoginException(
    switch (error) {
      'Invalid username or password' =>
        'Wrong username or password. Please check and try again.',
      'Account disabled' =>
        'This account is disabled. Please contact support.',
      'Account expired' =>
        'This account has expired'
            '${body['expires'] != null ? ' on ${body['expires']}' : ''}. '
            'Please renew to continue.',
      _ => error != null && error.isNotEmpty
          ? error
          : 'Sign-in failed (server error ${response.statusCode}). '
                'Please try again.',
    },
  );
}

bool _isExpired(String expires) {
  if (expires.isEmpty) return false;
  final today = DateTime.now();
  final todayKey =
      '${today.year.toString().padLeft(4, '0')}-'
      '${today.month.toString().padLeft(2, '0')}-'
      '${today.day.toString().padLeft(2, '0')}';
  return expires.compareTo(todayKey) < 0;
}

/// Owns the Pro session: restore + re-validate on start, sign-in,
/// sign-out. Credentials and proxies live in secure storage
/// (Android Keystore-backed) so the account can be re-validated and
/// its proxies refreshed on every app start.
class ProAuthNotifier extends AsyncNotifier<ProAuthState> {
  static const _storage = FlutterSecureStorage();

  @override
  Future<ProAuthState> build() async {
    final raw = await _storage.read(key: _sessionKey);
    if (raw == null) return const ProAuthState();

    Map<String, dynamic> saved;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return const ProAuthState();
      saved = decoded;
    } catch (_) {
      return const ProAuthState();
    }

    final username = (saved['username'] as String?) ?? '';
    final password = (saved['password'] as String?) ?? '';
    final expires = (saved['expires'] as String?) ?? '';
    if (username.isEmpty || password.isEmpty) {
      return const ProAuthState();
    }

    if (_isExpired(expires)) {
      await _storage.delete(key: _sessionKey);
      return ProAuthState(
        message:
            'Your account expired on $expires. '
            'Please renew, then sign in again.',
      );
    }

    // Re-validate against the dashboard so a disabled/expired account
    // or a changed proxy list takes effect on the next app start.
    try {
      final session = await _dashboardLogin(username, password);
      await _persist(username, password, session);
      return ProAuthState(session: session);
    } on ProLoginException catch (e) {
      if (e.message.startsWith('Could not reach')) {
        // Offline start within the paid period: keep working with the
        // cached proxies rather than locking the user out.
        final rawProxies = saved['proxies'];
        return ProAuthState(
          session: ProSession(
            username: username,
            expires: expires,
            balance: saved['balance'] is num
                ? saved['balance'] as num
                : num.tryParse('${saved['balance']}') ?? 0,
            offline: true,
            proxies: [
              if (rawProxies is List)
                for (final entry in rawProxies)
                  if (entry is Map<String, dynamic>)
                    ProProxy.fromJson(entry),
            ],
          ),
        );
      }
      await _storage.delete(key: _sessionKey);
      return ProAuthState(message: e.message);
    }
  }

  Future<void> _persist(
    String username,
    String password,
    ProSession session,
  ) {
    return _storage.write(
      key: _sessionKey,
      value: jsonEncode({
        'username': username,
        'password': password,
        'expires': session.expires,
        'balance': session.balance,
        'proxies': [for (final proxy in session.proxies) proxy.toJson()],
      }),
    );
  }

  /// Throws [ProLoginException] with a readable message on failure.
  Future<void> login(String username, String password) async {
    final session = await _dashboardLogin(username.trim(), password);
    await _persist(username.trim(), password, session);
    state = AsyncData(ProAuthState(session: session));
  }

  /// Re-fetches the account from the dashboard (new proxies,
  /// balance, expiry) without restarting the app. Throws
  /// [ProLoginException] with a readable message on failure; the
  /// current session is kept in that case.
  Future<ProSession> refresh() async {
    final raw = await _storage.read(key: _sessionKey);
    Map<String, dynamic> saved = const {};
    try {
      final decoded = raw == null ? null : jsonDecode(raw);
      if (decoded is Map<String, dynamic>) saved = decoded;
    } catch (_) {}
    final username = (saved['username'] as String?) ?? '';
    final password = (saved['password'] as String?) ?? '';
    if (username.isEmpty || password.isEmpty) {
      throw const ProLoginException('Please sign in again.');
    }
    final session = await _dashboardLogin(username, password);
    await _persist(username, password, session);
    state = AsyncData(ProAuthState(session: session));
    return session;
  }

  Future<void> logout(WidgetRef ref) async {
    await _storage.delete(key: _sessionKey);
    // Drop this profile's proxy routing so nothing keeps running
    // through the signed-out account's proxy behind the sign-in gate.
    try {
      await _clearProProxy(ref);
    } catch (e, s) {
      logger.w('Pro logout proxy cleanup failed', error: e, stackTrace: s);
    }
    state = const AsyncData(ProAuthState());
  }
}

final proAuthProvider = AsyncNotifierProvider<ProAuthNotifier, ProAuthState>(
  ProAuthNotifier.new,
);

/// Name of the sing-box proxy profile this feature manages inside each
/// user profile's own database.
String _proProxyProfileName(int pairIndex) => 'SadSha Proxy $pairIndex';

/// Creates the fixed Facebook 1-5 / TikTok 1-5 profile set if missing.
///
/// A fresh install starts with a single `Default` profile, which counts
/// toward the 10-profile cap, so it is renamed to `Facebook 1` (its data
/// is empty) instead of creating an eleventh profile.
Future<void> ensureProProfiles(WidgetRef ref) async {
  final repository = ref.read(profileRepositoryProvider.notifier);
  var existing = await ref.read(profileRepositoryProvider.future);
  final names = existing.map((profile) => profile.name).toSet();

  if (!names.contains('Facebook 1')) {
    for (final profile in existing) {
      if (profile.name == 'Default') {
        await repository.updateProfileMetadata(
          profile.copyWith.name('Facebook 1'),
        );
        names
          ..remove('Default')
          ..add('Facebook 1');
        break;
      }
    }
  }

  for (final name in proProfileNames) {
    if (!names.contains(name)) {
      await repository.createProfile(name: name);
      names.add(name);
    }
  }

  existing = await ref.read(profileRepositoryProvider.future);
  logger.i('Pro profiles ready: ${existing.length} profiles');
}

/// Points the *active* profile's routing at its pair proxy (or clears
/// routing when the account has no proxy for this pair).
///
/// Each user profile has its own database, so the sing-box profile row
/// is created/updated inside whichever profile is active; switching
/// profiles restarts the app and this runs again for the new profile.
Future<void> applyProProxyForActiveProfile(
  WidgetRef ref,
  ProSession session,
) async {
  final profiles = await ref.read(profileRepositoryProvider.future);
  final activeName = profiles
      .where((profile) => profile.uuidValue == filesystem.selectedProfile)
      .map((profile) => profile.name)
      .firstOrNull;
  final pairIndex = activeName == null ? null : proPairIndex(activeName);
  if (pairIndex == null) {
    logger.w('Pro: active profile "$activeName" is not a Pro profile');
    return;
  }

  final proxy = session.proxyForPair(pairIndex);
  if (proxy == null) {
    await _clearProProxy(ref);
    logger.w('Pro: no proxy assigned for pair $pairIndex ($activeName)');
    return;
  }

  final type = proxy.singboxType!;
  final spec = singboxProxyFormSpecs[type]!;
  final values = <String, String>{
    'server': proxy.host,
    'server_port': '${proxy.port}',
    if (type == SingboxProxyProfileType.socks)
      'version': proxy.protocol == 'socks4a'
          ? '4a'
          : proxy.protocol == 'socks4'
          ? '4'
          : '5',
    if (proxy.protocol == 'https') 'tls.enabled': 'true',
    'username': proxy.username,
    'password': proxy.password,
  };
  final configJson = spec.toConfigJson(values);
  final secretJson = spec.toSecretJson(values);

  final profilesRepo = ref.read(singboxProxyProfilesRepositoryProvider.notifier);
  final existing = await profilesRepo.fetchProfiles();
  final name = _proProxyProfileName(pairIndex);
  final current = existing.where((p) => p.name == name).firstOrNull;

  final String proxyProfileId;
  if (current == null) {
    final created = await profilesRepo.createProfile(
      name: name,
      type: type,
      configJson: configJson,
      secretJson: secretJson,
      autostart: true,
    );
    proxyProfileId = created.id;
  } else {
    proxyProfileId = current.id;
    await profilesRepo.updateProfile(
      current.copyWith(
        type: type,
        configJson: configJson,
        autostart: true,
      ),
      secretJson: secretJson,
    );
    if (secretJson == null) {
      await ref
          .read(singboxProxyCredentialsRepositoryProvider.notifier)
          .deleteSecretJson(proxyProfileId);
    }
  }

  final connection = SingboxProxyConnectionId(proxyProfileId);
  final routingRepo = ref.read(proxyRoutingSettingsRepositoryProvider.notifier);
  final routing = await routingRepo.fetchSettings();
  await routingRepo.updateSettings(
    (_) => ProxyRoutingSettings(
      regularTabsMode: ProxyRegularTabRoutingMode.all,
      regularTabsProxyConnectionId: connection,
      privateTabsProxyConnectionId: connection,
      isolationContextRoutes: routing.isolationContextRoutes,
    ),
  );

  // (Re)start so a changed proxy takes effect immediately; autostart
  // covers later cold starts.
  final runtime = ref.read(singboxProxyRuntimeRepositoryProvider.notifier);
  try {
    await runtime.stopProfiles([proxyProfileId]);
  } catch (_) {
    // Not running yet — starting below is what matters.
  }
  try {
    await runtime.startProfile(proxyProfileId);
  } catch (e, s) {
    // Routing already points at this proxy, so traffic waits/blocks
    // rather than leaking direct; autostart and on-demand start retry.
    // A dead proxy must not lock a valid account out of the app.
    logger.w('Pro proxy start failed', error: e, stackTrace: s);
  }
  logger.i(
    'Pro: $activeName routed through proxy $pairIndex '
    '(${proxy.protocol} ${proxy.host}:${proxy.port})',
  );
}

/// Removes Pro routing (and stops the managed proxy) in the active
/// profile. Used on logout and for pairs with no assigned proxy, so a
/// stale proxy from a previous account is never silently reused.
Future<void> _clearProProxy(WidgetRef ref) async {
  final routingRepo = ref.read(proxyRoutingSettingsRepositoryProvider.notifier);
  final routing = await routingRepo.fetchSettings();
  await routingRepo.updateSettings(
    (_) => ProxyRoutingSettings(
      regularTabsMode: ProxyRegularTabRoutingMode.container,
      regularTabsProxyConnectionId: null,
      privateTabsProxyConnectionId: null,
      isolationContextRoutes: routing.isolationContextRoutes,
    ),
  );

  final profilesRepo = ref.read(singboxProxyProfilesRepositoryProvider.notifier);
  final existing = await profilesRepo.fetchProfiles();
  final runtime = ref.read(singboxProxyRuntimeRepositoryProvider.notifier);
  for (final profile in existing.where(
    (p) => p.name.startsWith('SadSha Proxy '),
  )) {
    try {
      await runtime.stopProfiles([profile.id]);
    } catch (_) {}
    await profilesRepo.updateProfile(profile.copyWith(autostart: false));
  }
}

/// USA locale for Pro profiles (Qasim, 28 Dec 2026): pages see
/// en-US language/region. Note: Gecko takes the *timezone* from
/// Android itself and offers no per-profile timezone pref, so the
/// clock timezone still follows the phone; a true timezone spoof
/// needs a content-script extension (not in this build).
Future<void> applyProUsaLocale() async {
  try {
    await GeckoPrefService().applyPrefs({
      'intl.accept_languages': 'en-US,en',
      'intl.locale.requested': 'en-US',
    });
  } catch (e, s) {
    logger.w('Pro USA locale prefs failed', error: e, stackTrace: s);
  }
}

/// Warns that this pair has no proxy and opening it uses the direct
/// connection. Returns true when the user chooses to open anyway.
Future<bool> confirmOpenWithoutProxy(
  BuildContext context,
  String profileName,
) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      icon: const Icon(Icons.warning_amber_rounded, size: 36),
      title: const Text('No proxy assigned'),
      content: Text(
        '$profileName has no proxy assigned to your account. '
        'Opening it will use your direct internet connection, '
        'so Facebook/TikTok will see your real IP address.\n\n'
        'Open anyway?',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Open anyway'),
        ),
      ],
    ),
  );
  return result ?? false;
}

/// Result of checking a pair proxy's public IP (Qasim, 28 Dec 2026).
class ProIpCheckResult {
  final String ip;
  final String country;
  final String city;
  const ProIpCheckResult({
    required this.ip,
    required this.country,
    required this.city,
  });
}

class ProIpCheckException implements Exception {
  final String message;
  const ProIpCheckException(this.message);
  @override
  String toString() => message;
}

const _ipCheckHost = 'ip-api.com';
const _ipCheckPath = '/json/?fields=status,message,country,city,query';

/// Reads exactly [count] bytes from [iterator], or throws on close.
Future<Uint8List> _readExact(
  StreamIterator<Uint8List> iterator,
  List<int> buffer,
  int count,
) async {
  while (buffer.length < count) {
    if (!await iterator.moveNext()) {
      throw const ProIpCheckException('Proxy closed the connection.');
    }
    buffer.addAll(iterator.current);
  }
  final out = Uint8List.fromList(buffer.sublist(0, count));
  buffer.removeRange(0, count);
  return out;
}

/// Asks ip-api.com through [proxy] itself (SOCKS5 or HTTP), so the
/// answer is the IP Facebook/TikTok see for this pair — no browser
/// tab needed. Throws [ProIpCheckException] with a readable message.
Future<ProIpCheckResult> checkProProxyIp(ProProxy proxy) async {
  final Socket socket;
  try {
    socket = await Socket.connect(
      proxy.host,
      proxy.port,
      timeout: const Duration(seconds: 15),
    );
  } catch (_) {
    throw const ProIpCheckException(
      'Could not connect to the proxy. It may be offline or expired.',
    );
  }
  socket.setOption(SocketOption.tcpNoDelay, true);
  final iterator = StreamIterator<Uint8List>(socket);
  final buffer = <int>[];
  try {
    final isSocks = proxy.protocol.startsWith('socks');
    if (isSocks && proxy.protocol != 'socks5' && proxy.protocol != 'socks') {
      throw ProIpCheckException(
        'IP check supports SOCKS5/HTTP proxies, not ${proxy.protocol}.',
      );
    }
    if (isSocks) {
      final hasAuth = proxy.username.isNotEmpty;
      socket.add([0x05, hasAuth ? 0x02 : 0x01, 0x00, if (hasAuth) 0x02]);
      final greeting = await _readExact(iterator, buffer, 2)
          .timeout(const Duration(seconds: 15));
      if (greeting[0] != 0x05 || greeting[1] == 0xFF) {
        throw const ProIpCheckException('Proxy refused the connection.');
      }
      if (greeting[1] == 0x02) {
        final user = utf8.encode(proxy.username);
        final pass = utf8.encode(proxy.password);
        socket.add([0x01, user.length, ...user, pass.length, ...pass]);
        final auth = await _readExact(iterator, buffer, 2)
            .timeout(const Duration(seconds: 15));
        if (auth[1] != 0x00) {
          throw const ProIpCheckException(
            'Proxy username/password was rejected.',
          );
        }
      }
      final hostBytes = utf8.encode(_ipCheckHost);
      socket.add([
        0x05, 0x01, 0x00, 0x03, hostBytes.length, ...hostBytes, 0x00, 0x50,
      ]);
      final reply = await _readExact(iterator, buffer, 4)
          .timeout(const Duration(seconds: 15));
      if (reply[1] != 0x00) {
        throw const ProIpCheckException(
          'Proxy could not reach the IP check server.',
        );
      }
      final addressLength = switch (reply[3]) {
        0x01 => 4,
        0x04 => 16,
        0x03 => (await _readExact(iterator, buffer, 1)
                .timeout(const Duration(seconds: 15)))[0],
        _ => throw const ProIpCheckException('Unexpected proxy reply.'),
      };
      await _readExact(iterator, buffer, addressLength + 2)
          .timeout(const Duration(seconds: 15));
      socket.add(utf8.encode(
        'GET $_ipCheckPath HTTP/1.1\r\nHost: $_ipCheckHost\r\n'
        'Connection: close\r\n\r\n',
      ));
    } else {
      final auth = proxy.username.isEmpty
          ? ''
          : 'Proxy-Authorization: Basic '
              '${base64Encode(utf8.encode('${proxy.username}:${proxy.password}'))}\r\n';
      socket.add(utf8.encode(
        'GET http://$_ipCheckHost$_ipCheckPath HTTP/1.1\r\n'
        'Host: $_ipCheckHost\r\n$auth'
        'Connection: close\r\n\r\n',
      ));
    }

    final chunks = <int>[...buffer];
    buffer.clear();
    while (await iterator.moveNext().timeout(const Duration(seconds: 20))) {
      chunks.addAll(iterator.current);
      if (chunks.length > 65536) break;
    }
    final text = utf8.decode(chunks, allowMalformed: true);
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end <= start) {
      throw const ProIpCheckException(
        'Proxy answered, but the IP check failed. Try again.',
      );
    }
    final decoded = jsonDecode(text.substring(start, end + 1));
    if (decoded is! Map<String, dynamic> || decoded['status'] != 'success') {
      throw const ProIpCheckException(
        'IP check failed. The proxy may be offline or expired.',
      );
    }
    return ProIpCheckResult(
      ip: (decoded['query'] as String?) ?? '',
      country: (decoded['country'] as String?) ?? '',
      city: (decoded['city'] as String?) ?? '',
    );
  } on ProIpCheckException {
    rethrow;
  } on TimeoutException {
    throw const ProIpCheckException(
      'IP check timed out. The proxy may be slow or offline.',
    );
  } catch (_) {
    throw const ProIpCheckException(
      'IP check failed. The proxy may be offline or expired.',
    );
  } finally {
    await iterator.cancel();
    socket.destroy();
  }
}

/// "Check IP" dialog for one Pro profile: runs [checkProProxyIp]
/// through the pair proxy and shows IP, country and city.
Future<void> showProIpCheck(
  BuildContext context, {
  required String profileName,
  required int pairIndex,
  required ProProxy? proxy,
}) {
  return showDialog<void>(
    context: context,
    builder: (context) => _ProIpCheckDialog(
      profileName: profileName,
      pairIndex: pairIndex,
      proxy: proxy,
    ),
  );
}

class _ProIpCheckDialog extends StatefulWidget {
  final String profileName;
  final int pairIndex;
  final ProProxy? proxy;
  const _ProIpCheckDialog({
    required this.profileName,
    required this.pairIndex,
    required this.proxy,
  });

  @override
  State<_ProIpCheckDialog> createState() => _ProIpCheckDialogState();
}

class _ProIpCheckDialogState extends State<_ProIpCheckDialog> {
  Future<ProIpCheckResult>? _check;

  @override
  void initState() {
    super.initState();
    final proxy = widget.proxy;
    if (proxy != null) _check = checkProProxyIp(proxy);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final proxy = widget.proxy;
    return AlertDialog(
      icon: const Icon(Icons.public, size: 36),
      title: Text('${widget.profileName} — Check IP'),
      content: proxy == null
          ? const Text(
              'No proxy assigned to this profile, so it would use '
              'your direct internet connection.',
            )
          : FutureBuilder<ProIpCheckResult>(
              future: _check,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 3),
                      ),
                      SizedBox(width: 14),
                      Flexible(child: Text('Checking through the proxy…')),
                    ],
                  );
                }
                if (snapshot.hasError) {
                  return Text(
                    '${snapshot.error}',
                    style: TextStyle(color: theme.colorScheme.error),
                  );
                }
                final result = snapshot.data!;
                final place = [
                  if (result.city.isNotEmpty) result.city,
                  if (result.country.isNotEmpty) result.country,
                ].join(', ');
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      result.ip,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (place.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(place, style: theme.textTheme.titleMedium),
                    ],
                    const SizedBox(height: 10),
                    Text(
                      'Proxy ${widget.pairIndex} · ${proxy.displayLabel} '
                      '(${proxy.protocol}) — this is the IP '
                      'Facebook/TikTok see for ${widget.profileName}.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                );
              },
            ),
      actions: [
        if (proxy != null)
          TextButton(
            onPressed: () => setState(() => _check = checkProProxyIp(proxy)),
            child: const Text('Check again'),
          ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

/// Sign-in gate for the Pro build: nothing (profiles or tabs) is shown
/// until a valid dashboard session exists and the fixed profile set +
/// pair proxy have been applied for the active profile.
class ProGate extends ConsumerStatefulWidget {
  final Widget child;
  const ProGate({required this.child, super.key});

  @override
  ConsumerState<ProGate> createState() => _ProGateState();
}

class _ProGateState extends ConsumerState<ProGate> {
  String? _setupKey;
  Future<void>? _setup;

  Future<void> _runSetup(ProSession session) async {
    await ensureProProfiles(ref);
    await applyProProxyForActiveProfile(ref, session);
    await applyProUsaLocale();
  }

  @override
  Widget build(BuildContext context) {
    if (!appVariant.isPro) return widget.child;

    final auth = ref.watch(proAuthProvider);
    return auth.when(
      loading: () => const _ProSplash(message: 'Checking your account…'),
      error: (_, _) => _ProSignInScreen(
        initialMessage: 'Something went wrong. Please sign in again.',
      ),
      data: (state) {
        final session = state.session;
        if (session == null) {
          _setupKey = null;
          _setup = null;
          return _ProSignInScreen(initialMessage: state.message);
        }

        final key =
            '${session.username}|${session.expires}|'
            '${session.proxies.map((p) => '${p.host}:${p.port}').join(',')}';
        if (_setupKey != key) {
          _setupKey = key;
          _setup = _runSetup(session);
        }

        return FutureBuilder<void>(
          future: _setup,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const _ProSplash(message: 'Setting up your profiles…');
            }
            if (snapshot.hasError) {
              logger.w('Pro setup failed', error: snapshot.error);
              return _ProSplash(
                message:
                    'Could not set up profiles/proxy. '
                    'Please restart the app.',
                action: FilledButton(
                  onPressed: () => setState(() {
                    _setup = _runSetup(session);
                  }),
                  child: const Text('Try again'),
                ),
              );
            }
            return widget.child;
          },
        );
      },
    );
  }
}

class _ProSplash extends StatelessWidget {
  final String message;
  final Widget? action;
  const _ProSplash({required this.message, this.action});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Image.asset('assets/icon/icon.png', width: 72, height: 72),
                const SizedBox(height: 20),
                const CircularProgressIndicator(),
                const SizedBox(height: 16),
                Text(message, textAlign: TextAlign.center),
                if (action != null) ...[
                  const SizedBox(height: 16),
                  action!,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ProSignInScreen extends ConsumerStatefulWidget {
  final String? initialMessage;
  const _ProSignInScreen({this.initialMessage});

  @override
  ConsumerState<_ProSignInScreen> createState() => _ProSignInScreenState();
}

class _ProSignInScreenState extends ConsumerState<_ProSignInScreen> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  bool _obscure = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _error = widget.initialMessage;
  }

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final username = _username.text.trim();
    if (username.isEmpty || _password.text.isEmpty) {
      setState(() => _error = 'Enter your username and password.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref
          .read(proAuthProvider.notifier)
          .login(username, _password.text);
    } on ProLoginException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Sign-in failed. Please try again.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Image.asset(
                    'assets/icon/icon.png',
                    width: 80,
                    height: 80,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Social Clone Pro',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '5 Facebook + 5 TikTok profiles',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 32),
                TextField(
                  controller: _username,
                  enabled: !_busy,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: 'Username',
                    prefixIcon: Icon(Icons.person),
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _password,
                  enabled: !_busy,
                  obscureText: _obscure,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    labelText: 'Password',
                    prefixIcon: const Icon(Icons.lock),
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _obscure ? Icons.visibility : Icons.visibility_off,
                      ),
                      onPressed: () => setState(() => _obscure = !_obscure),
                    ),
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.error_outline,
                          color: theme.colorScheme.onErrorContainer,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _error!,
                            style: TextStyle(
                              color: theme.colorScheme.onErrorContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 24),
                SizedBox(
                  height: 56,
                  child: FilledButton(
                    onPressed: _busy ? null : _submit,
                    child: _busy
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 3),
                          )
                        : const Text(
                            'Sign In',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                  ),
                ),
                const SizedBox(height: 24),
                Text(
                  'Powered by SadSha',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
