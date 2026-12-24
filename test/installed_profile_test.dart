import 'dart:io';

import 'package:fl_tty/fl_tty.dart';
import 'package:flutter_test/flutter_test.dart';

/// Which version a system is at once its own package manager has had a turn.
///
/// The `os-release` texts are the ones the manifest's images carry.
void main() {
  setUpAll(() {
    LinuxDistros.adopt(
      RootfsManifest.parse(File('assets/rootfs_manifest.json').readAsStringSync()),
    );
  });

  const rocky103 =
      'NAME="Rocky Linux"\nVERSION="10.3 (Red Quartz)"\nID="rocky"\n'
      'ID_LIKE="rhel centos fedora"\nVERSION_ID="10.3"\n';
  const ubuntu24045 =
      'PRETTY_NAME="Ubuntu 24.04.5 LTS"\nNAME="Ubuntu"\nVERSION_ID="24.04"\n'
      'VERSION="24.04.5 LTS (Noble Numbat)"\nVERSION_CODENAME=noble\nID=ubuntu\n';
  const ubuntu26041 =
      'VERSION_ID="26.04"\nVERSION="26.04.1 LTS (Resolute Raccoon)"\n'
      'VERSION_CODENAME=resolute\nID=ubuntu\n';
  const alpine3228 = 'NAME="Alpine Linux"\nID=alpine\nVERSION_ID=3.22.8\n';

  LinuxProfile of(LinuxDistro distro, String version, String branch) =>
      LinuxProfile(id: 'a', distro: distro, version: version, label: 'Mine', branch: branch);

  test('an upgrade from inside is the version, and nothing is offered', () {
    for (final (distro, old, branch, text, now) in [
      (LinuxDistro.rocky, '10.2', '10', rocky103, '10.3'),
      (LinuxDistro.ubuntu, '24.04.3', 'noble', ubuntu24045, '24.04.5'),
      (LinuxDistro.alpine, '3.22.1', 'v3.22', alpine3228, '3.22.8'),
    ]) {
      final installed = of(distro, old, branch);
      expect(Rootfs.isOutdated(installed), isTrue);
      final upgraded = upgradedProfile(installed, text);
      expect(upgraded, of(distro, now, branch));
      expect(Rootfs.isOutdated(upgraded), isFalse);
    }
  });

  test('an upgrade across series is that series', () {
    expect(
      upgradedProfile(of(LinuxDistro.ubuntu, '24.04.5', 'noble'), ubuntu26041),
      of(LinuxDistro.ubuntu, '26.04.1', 'resolute'),
    );
  });

  test('a system on edge is offered no update of the series it left', () {
    final edge = upgradedProfile(
      of(LinuxDistro.alpine, '3.22.1', 'v3.22'),
      'ID=alpine\nVERSION_ID=3.24.0_alpha20261101\n',
    );
    expect(edge.branch, 'v3.24');
    expect(Rootfs.isOutdated(edge), isFalse);
  });

  test('a marker without a series takes the one the system names', () {
    expect(
      upgradedProfile(of(LinuxDistro.ubuntu, '24.04.5', ''), ubuntu24045).branch,
      'noble',
    );
  });

  test('an earlier, foreign or unreadable os-release changes nothing', () {
    final rocky = of(LinuxDistro.rocky, '10.4', '10');
    for (final text in [rocky103, ubuntu26041, '', 'ID=rocky\n', '=\nVERSION_ID="\nID="rocky"']) {
      expect(upgradedProfile(rocky, text), rocky);
    }
    final unnamed = of(LinuxDistro.rocky, '10.4', '');
    expect(upgradedProfile(unnamed, rocky103), unnamed);
  });

  group('on disk', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('sbm-os-release-');
      Directory('${dir.path}/root/etc').createSync(recursive: true);
      Directory('${dir.path}/root/usr/lib').createSync(recursive: true);
    });

    tearDown(() => dir.delete(recursive: true));

    final installed = of(LinuxDistro.rocky, '10.2', '10');
    void mark() => File('${dir.path}/root/${LinuxProfile.marker}').writeAsStringSync(installed.encode());
    Future<LinuxProfile?> read() => readInstalledProfile('${dir.path}/root', 'a');

    test('through the link a distribution ships', () async {
      mark();
      File('${dir.path}/root/usr/lib/os-release').writeAsStringSync(rocky103);
      for (final target in ['../usr/lib/os-release', '/usr/lib/os-release']) {
        final link = Link('${dir.path}/root/etc/os-release')..createSync(target);
        expect((await read())?.version, '10.3', reason: target);
        link.deleteSync();
      }
    }, skip: Platform.isWindows ? 'needs symbolic links' : null);

    test('never from outside the tree', () async {
      mark();
      File('${dir.path}/outside').writeAsStringSync(rocky103);
      Link('${dir.path}/root/etc/os-release').createSync('../../outside');
      expect(await read(), installed);
    }, skip: Platform.isWindows ? 'needs symbolic links' : null);

    test('nor one too large to be one', () async {
      mark();
      File('${dir.path}/root/etc/os-release').writeAsStringSync('$rocky103#${'x' * (64 << 10)}');
      expect(await read(), installed);
    });

    test('without one, the marker stands', () async {
      mark();
      expect(await read(), installed);
    });

    test('without a marker, nothing is installed', () async {
      File('${dir.path}/root/etc/os-release').writeAsStringSync(rocky103);
      expect(await read(), isNull);
    });
  });
}
