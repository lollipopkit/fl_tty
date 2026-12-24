import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/src/rootfs/guest_mode.dart';
import 'package:fl_tty/src/rootfs/linux_distro.dart';

/// Replacing and removing the trees of a container, one subdirectory each.
///
/// A name starting with a dot is never a system: a scan skips it, so what is
/// on its way in or out is not offered as one.
abstract final class RootfsTrees {
  static const _previous = '.previous-';
  static const _trash = '.trash-';
  static const _install = '.install-';
  static const _unpack = '.unpack-';

  static String stagingPath(String container, String id) =>
      container.joinPath('.$id$_install${ShortId.generate()}');

  /// Deletes a guest's tree, whatever modes the guest left in it.
  ///
  /// Root in the guest is this app outside it, so a directory without owner
  /// write (`rpm` puts Rocky's `/usr/bin` back to 0555) refuses to have its
  /// entries deleted.
  static Future<void> remove(Directory tree) async {
    if (!await tree.exists()) return;
    try {
      await tree.delete(recursive: true);
    } on FileSystemException {
      final path = tree.path;
      await Isolate.run(() => _openDirectories(Directory(path)));
      await tree.delete(recursive: true);
    }
  }

  static void _openDirectories(Directory dir) {
    // Through `chmod` only for a real directory: it follows a link, and a
    // guest's may point anywhere.
    if (dir.statSync().mode & _ownerRwx != _ownerRwx) {
      chmodGuestFile(dir.path, _ownerRwx);
    }
    for (final child in dir.listSync(followLinks: false)) {
      if (child is Directory) _openDirectories(child);
    }
  }

  static const _ownerRwx = 0x1C0; // 0700

  /// Moves the finished tree at [staging] to [id], over the one there when
  /// [replacing].
  static Future<void> commit(
    String container,
    String id,
    String staging, {
    required bool replacing,
  }) async {
    final root = container.joinPath(id);
    final rootType = await FileSystemEntity.type(root, followLinks: false);
    if (replacing && rootType != FileSystemEntityType.directory) {
      throw StateError('The Linux system changed while it was being replaced');
    }
    if (!replacing && rootType != FileSystemEntityType.notFound) {
      throw StateError('The Linux system destination already exists');
    }
    if (!replacing) {
      await Directory(staging).rename(root);
      return;
    }

    final previous = await Directory(
      root,
    ).rename(container.joinPath('.$id$_previous${ShortId.generate()}'));
    try {
      await Directory(staging).rename(root);
    } catch (_) {
      await previous.rename(root);
      rethrow;
    }
    try {
      await remove(await _toTrash(container, previous));
    } catch (e, s) {
      // The new system is in place; [sweep] tries this one again.
      Loggers.app.warning('Could not remove previous Linux system', e, s);
    }
  }

  /// Takes [id] out of the container, then deletes it: stopped halfway, it is
  /// not a system with files missing.
  static Future<void> discard(String container, String id) async =>
      remove(await _toTrash(container, Directory(container.joinPath(id))));

  static Future<Directory> _toTrash(String container, Directory tree) =>
      tree.rename(container.joinPath('$_trash${ShortId.generate()}'));

  /// Settles what a killed app or a failed delete left behind. Call before
  /// anything is being installed.
  ///
  /// Completes once the systems are where they belong. [deleted] is the rest,
  /// which is hundreds of megabytes and nothing to hold a launch up for.
  static Future<({Future<void> deleted})> sweep(String container) async {
    final dir = Directory(container);
    if (!await dir.exists()) return (deleted: Future<void>.value());

    final doomed = <Directory>[];
    for (final entry in await dir.list(followLinks: false).toList()) {
      if (entry is! Directory) continue;
      final name = entry.path.split(Platform.pathSeparator).last;
      final at = name.lastIndexOf(_previous);
      if (name.startsWith(_trash) ||
          name.startsWith(_unpack) ||
          name.startsWith('.') && name.contains(_install)) {
        doomed.add(entry);
      } else if (name.startsWith('.') && at > 1) {
        // Killed between the two renames of [commit], this is the system.
        final root = container.joinPath(name.substring(1, at));
        if (await FileSystemEntity.type(root, followLinks: false) ==
            FileSystemEntityType.notFound) {
          await entry.rename(root);
        } else {
          // Renamed before it is deleted: half of it, met by the next sweep
          // with [root] gone, would be put back as the system.
          doomed.add(await _toTrash(container, entry));
        }
      } else if (at > 0 &&
          !await File(entry.path.joinPath(LinuxProfile.marker)).exists()) {
        // TODO: remove once no install can still have one. Named without the
        // dot, a half-deleted previous system stayed; one that kept its marker
        // is listed, and is its owner's to delete.
        doomed.add(entry);
      }
    }
    return (deleted: _removeAll(doomed));
  }

  static Future<void> _removeAll(List<Directory> trees) async {
    for (final tree in trees) {
      try {
        await remove(tree);
      } catch (e, s) {
        Loggers.app.warning('Could not remove a leftover Linux tree', e, s);
      }
    }
  }
}
