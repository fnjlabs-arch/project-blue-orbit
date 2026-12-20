/*
 * This file is part of Social Clone
 * (see https://github.com/fnjlabs-arch/Social-Clone).
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU Affero General Public License as
 * published by the Free Software Foundation, either version 3 of the
 * License, or (at your option) any later version.
 */

import 'package:flutter/material.dart';

/// Social Clone is completely FREE (Qasim, 20 Dec 2026): no license code,
/// no plan, no activation. The gate is a pass-through that returns
/// [child] directly; the free profile cap (10) is enforced
/// at profile-creation time, not here.
class LicenseGate extends StatelessWidget {
  final Widget child;

  const LicenseGate({required this.child, super.key});

  @override
  Widget build(BuildContext context) => child;
}
