import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/src/rootfs/guest_path.dart';
import 'package:fl_tty/src/rootfs/linux_distro.dart';
import 'package:fl_tty/src/rootfs/rootfs_manifest.dart';

/// The system at [root], or null when no install of one finished there.
///
/// The marker says what was unpacked, and the guest's own `os-release` what it
/// has been upgraded to since: a package manager moves the second only, and an
/// update offered by the first would replace a system that already has it.
Future<LinuxProfile?> readInstalledProfile(String root, String id) async {
  // The marker rather than the rootfs readiness check: it is written last and
  // its presence is what says the extraction finished.
  final marker = File(root.joinPath(LinuxProfile.marker));
  if (!await marker.exists()) return null;
  final profile = LinuxProfile.decode(id, await marker.readAsString());
  final osRelease = await _readOsRelease(root);
  return osRelease == null ? profile : upgradedProfile(profile, osRelease);
}

const _maxOsRelease = 64 << 10;

/// The file is the guest's to write, so it is confined to the tree and capped.
Future<String?> _readOsRelease(String root) async {
  for (final guest in const ['/etc/os-release', '/usr/lib/os-release']) {
    final path = await resolveWithinRoot(root, guest);
    if (path == null) continue;
    try {
      // A pipe would hold the read for ever.
      if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
        continue;
      }
      final bytes = BytesBuilder(copy: false);
      await File(path).openRead(0, _maxOsRelease + 1).forEach(bytes.add);
      if (bytes.length > _maxOsRelease) continue;
      return utf8.decode(bytes.takeBytes(), allowMalformed: true);
    } on FileSystemException {
      continue;
    }
  }
  return null;
}

/// [profile] as [osRelease] describes it, when that is another series or a
/// later release of the same one.
///
/// Never an earlier one: an image whose `os-release` lagged behind the version
/// it was published as would be offered its own update for ever.
LinuxProfile upgradedProfile(LinuxProfile profile, String osRelease) {
  final fields = <String, String>{};
  for (final line in osRelease.split('\n')) {
    final at = line.indexOf('=');
    if (at <= 0) continue;
    final value = line.substring(at + 1).trim();
    final quoted =
        value.length >= 2 &&
        (value[0] == '"' || value[0] == "'") &&
        value.endsWith(value[0]);
    fields[line.substring(0, at).trim()] = quoted
        ? value.substring(1, value.length - 1)
        : value;
  }
  if (fields['ID'] != profile.distro.id) return profile;

  final id = fields['VERSION_ID'] ?? '';
  // The manifest's version and series, in each distribution's own words.
  final (version, branch) = switch (profile.distro) {
    LinuxDistro.alpine => (
      id,
      switch (RegExp(r'^\d+\.\d+').stringMatch(id)) {
        final series? => 'v$series',
        null => '',
      },
    ),
    // `VERSION_ID` stops at 26.04; the point release is only in `VERSION`.
    LinuxDistro.ubuntu => (
      RegExp(r'^\d+(\.\d+)+').stringMatch(fields['VERSION'] ?? '') ?? id,
      fields['VERSION_CODENAME'] ?? '',
    ),
    LinuxDistro.rocky => (id, id.split('.').first),
  };
  if (!version.startsWith(RegExp(r'\d')) || branch.isEmpty) return profile;

  final order = compareRootfsVersions(version, profile.version);
  if (order != null && order < 0) return profile;
  return profile.copyWith(version: version, branch: branch);
}
