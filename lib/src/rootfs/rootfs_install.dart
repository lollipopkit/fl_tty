import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/src/rootfs/guest_path.dart';
import 'package:fl_tty/src/rootfs/linux_distro.dart';
import 'package:fl_tty/src/rootfs/linux_seed.dart';
import 'package:fl_tty/src/rootfs/rootfs_manifest.dart';
import 'package:fl_tty/src/rootfs/rootfs_trees.dart';
import 'package:fl_tty/src/rootfs/rootfs_unpack.dart';

/// Makes [profile] in [container] a system of [release], over the one there
/// when [replacing].
///
/// Built beside the live tree and moved into place once complete: a cancelled
/// download, another digest or a full disk leaves the last good system as it
/// was, and nothing half-installed to be mistaken for a working one.
///
/// [seed] adds what the platform needs beside the common files, in the tree it
/// is given. [beforeSwap] is what has to happen to the old tree first; what it
/// throws leaves that tree in place.
Future<void> installRootfs({
  required String container,
  required LinuxProfile profile,
  required RootfsRelease release,
  required String mirror,
  required bool replacing,
  Future<void> Function(String root)? seed,
  Future<void> Function()? beforeSwap,
  void Function(double? progress)? onProgress,
  CancelToken? cancel,
}) async {
  final distro = profile.distro;
  final source = release.source;
  final staging = Directory(RootfsTrees.stagingPath(container, profile.id));
  await staging.create(recursive: true);
  final root = staging.path;
  final archive = File(root.joinPath('rootfs.tar.gz'));
  try {
    await _download(
      source.urlOn(mirror, distro.defaultMirror),
      archive.path,
      limit: source.sizeBytes,
      // The download is most of the wait, so it owns most of the bar; the
      // unpacking gets the last tenth.
      onProgress: (done) =>
          onProgress?.call(done == null ? null : done * 0.9),
      cancel: cancel,
    );

    // Streamed: there is no reason for memory to be a limit.
    final digest = (await sha256.bind(archive.openRead()).first).toString();
    if (digest != source.sha256) {
      throw StateError(
        'The system did not match its digest and was discarded. '
        'Expected ${source.sha256}, got $digest.',
      );
    }

    await RootfsUnpack.extract(
      archive,
      staging,
      source: source,
      onProgress: onProgress,
    );
    await archive.delete();

    // Without these `apk` reaches nothing: the guest's sockets work and an
    // address literal is fetched fine, but there is no resolver, so every
    // mirror is a "temporary error" and every package is missing. Measured on
    // a device by `integration_test/ios_load_test.dart`.
    await seedResolvConf(root, nameservers: linuxNameservers());
    await seedRepositories(
      root,
      distro: distro,
      release: release,
      mirror: mirror,
    );
    await seedChsh(root, force: true);
    await seed?.call(root);
    // Last: it is the record that this finished.
    await writeGuestTextFile(
      await rootfsFileForWrite(root, '/${LinuxProfile.marker}'),
      profile.encode(),
    );

    await beforeSwap?.call();
    await RootfsTrees.commit(
      container,
      profile.id,
      root,
      replacing: replacing,
    );
  } catch (_) {
    await RootfsTrees.remove(staging);
    rethrow;
  }
}

/// Stops at [limit] bytes: what the manifest signs for is no longer than that.
Future<void> _download(
  String url,
  String path, {
  required int limit,
  required void Function(double? done) onProgress,
  CancelToken? cancel,
}) async {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(minutes: 10),
    ),
  );
  final internalCancel = CancelToken();
  var oversized = false;
  if (cancel != null) {
    if (cancel.isCancelled) {
      internalCancel.cancel(cancel.cancelError?.error);
    } else {
      unawaited(
        cancel.whenCancel.then((e) {
          if (!internalCancel.isCancelled) {
            internalCancel.cancel(e.error);
          }
        }),
      );
    }
  }
  try {
    await dio.download(
      url,
      path,
      cancelToken: internalCancel,
      onReceiveProgress: (got, total) {
        if (got > limit || (total > 0 && total > limit)) {
          oversized = true;
          if (!internalCancel.isCancelled) {
            internalCancel.cancel();
          }
          return;
        }
        onProgress(total > 0 ? (got / total).clamp(0.0, 1.0) : null);
      },
    );
  } on DioException catch (e) {
    if (e.type == DioExceptionType.cancel && oversized) {
      throw StateError('Rootfs archive exceeded $limit bytes');
    }
    rethrow;
  } finally {
    dio.close();
  }
}
