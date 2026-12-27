/*
 * This file is part of Social Clone
 * (see https://github.com/fnjlabs-arch/Social-Clone).
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU Affero General Public License as
 * published by the Free Software Foundation, either version 3 of the
 * License, or (at your option) any later version.
 */

/// Which single-platform app this build is (Qasim, 9 Dec 2026 split).
///
/// Set at build time: `--dart-define=APP_VARIANT=tiktok|facebook|pro`.
/// The two split apps share this codebase; each shows only its own
/// platform button and only allows its own platform's hosts.
/// Default (no define) is the legacy combined Social Clone.
/// `pro` is Social Clone Pro (27 Dec 2026): one app, fixed
/// 5 Facebook + 5 TikTok profiles, dashboard sign-in, pair proxies.
enum AppVariant {
  combined('Social Clone'),
  tiktok('Social Clone TikTok'),
  facebook('Social Clone Facebook'),
  pro('Social Clone Pro');

  final String displayName;
  const AppVariant(this.displayName);

  bool get showsTikTok => this != AppVariant.facebook;
  bool get showsFacebook => this != AppVariant.tiktok;
  bool get isPro => this == AppVariant.pro;
}

const String _variantName =
    String.fromEnvironment('APP_VARIANT', defaultValue: 'combined');

const AppVariant appVariant = _variantName == 'tiktok'
    ? AppVariant.tiktok
    : _variantName == 'facebook'
        ? AppVariant.facebook
        : _variantName == 'pro'
            ? AppVariant.pro
            : AppVariant.combined;
