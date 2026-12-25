@TestOn('!windows')
library;

import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:fl_tty/fl_tty.dart';
import 'package:fl_tty/src/rootfs/rootfs_install.dart';
import 'package:flutter_test/flutter_test.dart';

/// Updating a system, up to and past where the old one goes.
void main() {
  const installed = LinuxProfile(
    id: 'alpine',
    distro: LinuxDistro.alpine,
    version: '3.21.0',
    branch: 'v3.21',
    label: 'mine',
  );

  late Directory container;
  late HttpServer server;
  late List<int> archive;

  /// Holds back the end of the download until completed.
  Completer<void>? held;

  /// Completes once the first chunk has been flushed by the test server.
  Completer<void>? firstChunkSent;

  setUpAll(() {
    LinuxDistros.adopt(
      RootfsManifest.parse(
        File('assets/rootfs_manifest.json').readAsStringSync(),
      ),
    );
  });

  setUp(() async {
    held = null;
    firstChunkSent = null;
    container = await Directory.systemTemp.createTemp('rootfs-install-');
    final old = Directory('${container.path}/alpine')..createSync();
    File('${old.path}/.installed').writeAsStringSync(installed.encode());
    File('${old.path}/mine').writeAsStringSync('kept');
    archive = GZipEncoder().encodeBytes(
      TarEncoder().encodeBytes(
        Archive()..add(ArchiveFile.string('etc/os-release', 'ID=alpine')),
      ),
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final res = req.response..contentLength = archive.length;
      try {
        res.add(archive.sublist(0, 10));
        await res.flush();
        if (firstChunkSent?.isCompleted == false) firstChunkSent!.complete();
        await held?.future;
        res.add(archive.sublist(10));
        await res.close();
      } catch (_) {}
    });
  });

  tearDown(() async {
    if (held?.isCompleted == false) held!.complete();
    await server.close(force: true);
    await container.delete(recursive: true);
  });

  RootfsRelease release({String? digest, int? size}) => RootfsRelease(
    version: '3.21.1',
    branch: 'v3.21',
    rootfs: null,
    upstream: RootfsSource(
      url: 'http://127.0.0.1:${server.port}/rootfs.tar.gz',
      sha256: digest ?? sha256.convert(archive).toString(),
      sizeBytes: size ?? archive.length,
      layout: LinuxRootfsLayout.plain,
      compression: LinuxRootfsCompression.gzip,
      followsMirror: false,
    ),
  );

  Future<void> update(
    RootfsRelease release, {
    Future<void> Function()? beforeSwap,
    CancelToken? cancel,
  }) => installRootfs(
    container: container.path,
    profile: installed.copyWith(version: release.version),
    release: release,
    mirror: LinuxDistro.alpine.defaultMirror,
    replacing: true,
    beforeSwap: beforeSwap,
    cancel: cancel,
  );

  Future<void> expectUntouched() async {
    expect(File('${container.path}/alpine/mine').readAsStringSync(), 'kept');
    expect(
      await readInstalledProfile('${container.path}/alpine', 'alpine'),
      installed,
    );
    expect(container.listSync(), hasLength(1), reason: 'nothing left beside it');
  }

  test('an update that is cancelled leaves the system', () async {
    held = Completer();
    firstChunkSent = Completer();
    final cancel = CancelToken();
    final updating = expectLater(
      update(release(), cancel: cancel),
      throwsA(isA<DioException>()),
    );
    await firstChunkSent!.future;
    cancel.cancel();
    await updating;
    await expectUntouched();
  });

  test('so does another file than was signed for', () async {
    await expectLater(update(release(digest: '0' * 64)), throwsStateError);
    await expectUntouched();
    final cancel = CancelToken();
    await expectLater(
      update(release(size: 5), cancel: cancel),
      throwsStateError,
    );
    expect(cancel.isCancelled, isFalse);
    await expectUntouched();
  });

  test('and one the platform will not let go of', () async {
    await expectLater(
      update(release(), beforeSwap: () => throw StateError('in use')),
      throwsStateError,
    );
    await expectUntouched();
  });

  test('one that completes takes its place', () async {
    late bool there;
    await update(
      release(),
      beforeSwap: () async =>
          there = File('${container.path}/alpine/mine').existsSync(),
    );
    expect(there, isTrue);
    final root = '${container.path}/alpine';
    expect(File('$root/mine').existsSync(), isFalse);
    expect(File('$root/etc/os-release').readAsStringSync(), 'ID=alpine');
    expect(File('$root/rootfs.tar.gz').existsSync(), isFalse);
    final now = await readInstalledProfile(root, 'alpine');
    expect(now?.version, '3.21.1');
    expect(now?.label, 'mine');
    expect(container.listSync(), hasLength(1));
  });
}
