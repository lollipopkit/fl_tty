import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

/// `chmod`, which `dart:io` has not got and a file written into a guest cannot
/// do without.
///
/// Through libc rather than `chmod(1)`: iOS refuses to start a process, which
/// is the same refusal that put an interpreter on that platform. The symbol is
/// in the process on both.
///
/// The iOS sandbox refuses set-id bits, and iOS 27 the sticky bit too, failing
/// the whole call: `/tmp` stayed 0755 and apt's `_apt` user could not write its
/// temporary files. So a refused mode is applied without those bits, and the
/// full guest mode is recorded where `realfs` reads it back.
void chmodGuestFile(String path, int mode) {
  final chmod = _chmod;
  if (chmod == null) return;
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound ||
      type == FileSystemEntityType.link) {
    return;
  }
  final origMode = FileStat.statSync(path).mode & _permMask;
  final pointer = path.toNativeUtf8();
  try {
    final guestMode = mode & _permMask;
    final wasUnreadable = (origMode & 0x100) == 0;
    final hasMetaBefore = !wasUnreadable && _hasGuestMeta(pointer);
    if (chmod(pointer.cast(), guestMode) == 0) {
      final needsSync =
          hasMetaBefore ||
          (wasUnreadable &&
              ((guestMode & 0x100) == 0 || _hasGuestMeta(pointer)));
      if (needsSync) {
        _syncMetaAfterChmod(pointer, guestMode, type: type);
      }
      return;
    }
    final special = guestMode & _specialBits;
    if (special == 0) return;
    final baseMode = guestMode & _rwxMask;
    if (_setxattr == null) {
      chmod(pointer.cast(), baseMode);
      return;
    }
    final minHost = type == FileSystemEntityType.directory ? 0x1C0 : 0x180;
    final hostMode = baseMode | minHost;
    if (chmod(pointer.cast(), hostMode) != 0) return;
    final recorded = _recordGuestMeta(
      pointer,
      special,
      fullMode: guestMode,
      rawPath: path,
    );
    if (!recorded) {
      chmod(pointer.cast(), baseMode);
    }
  } finally {
    malloc.free(pointer);
  }
}

/// Set-id and sticky: `S_ISUID | S_ISGID | S_ISVTX`.
const _specialBits = 0xE00;
const _permMask = 0xFFF;
const _rwxMask = 0x1FF;
const _metaByteLength = 16;
const _legacyMetaByteLength = 12;
const _metaUnset = 0xFFFFFFFF;
const _xattrNoFollow = 1;
const _metaXattrName = 'com.lollipopkit.iul.meta';
// TODO(#24): Remove legacy `com.flul.meta` migration fallback once existing
// rootfs installations have migrated to `com.lollipopkit.iul.meta`.
const _legacyMetaXattrName = 'com.flul.meta';

bool _hasGuestMeta(Pointer<Utf8> path) {
  final getxattr = _getxattr;
  if (getxattr == null) return false;
  final name = _metaXattrName.toNativeUtf8();
  final legacyName = _legacyMetaXattrName.toNativeUtf8();
  try {
    if (getxattr(path.cast(), name.cast(), nullptr, 0, 0, _xattrNoFollow) >=
        0) {
      return true;
    }
    // TODO(#24): Drop legacy `com.flul.meta` probe.
    return getxattr(
          path.cast(),
          legacyName.cast(),
          nullptr,
          0,
          0,
          _xattrNoFollow,
        ) >=
        0;
  } finally {
    malloc.free(name);
    malloc.free(legacyName);
  }
}

({int uid, int gid, int specialBits, int fullMode, bool found}) _readMeta(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Utf8> legacyName,
  Pointer<Uint8> buf,
) {
  final getxattr = _getxattr;
  if (getxattr == null) {
    return (
      uid: _metaUnset,
      gid: _metaUnset,
      specialBits: _metaUnset,
      fullMode: _metaUnset,
      found: false,
    );
  }
  var n = getxattr(
    path.cast(),
    name.cast(),
    buf.cast(),
    _metaByteLength,
    0,
    _xattrNoFollow,
  );
  if (n != _metaByteLength && n != _legacyMetaByteLength) {
    // TODO(#24): Drop legacy `com.flul.meta` read fallback.
    n = getxattr(
      path.cast(),
      legacyName.cast(),
      buf.cast(),
      _metaByteLength,
      0,
      _xattrNoFollow,
    );
  }
  if (n != _metaByteLength && n != _legacyMetaByteLength) {
    return (
      uid: _metaUnset,
      gid: _metaUnset,
      specialBits: _metaUnset,
      fullMode: _metaUnset,
      found: false,
    );
  }
  final bytes = buf.asTypedList(_metaByteLength);
  final data = ByteData.sublistView(bytes);
  return (
    uid: data.getUint32(0, Endian.little),
    gid: data.getUint32(4, Endian.little),
    specialBits: data.getUint32(8, Endian.little),
    fullMode: n == _metaByteLength
        ? data.getUint32(12, Endian.little)
        : _metaUnset,
    found: true,
  );
}

void _encodeMeta(
  Pointer<Uint8> buf, {
  required int uid,
  required int gid,
  required int specialBits,
  required int fullMode,
}) {
  final bytes = buf.asTypedList(_metaByteLength);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, uid, Endian.little);
  data.setUint32(4, gid, Endian.little);
  data.setUint32(8, specialBits, Endian.little);
  data.setUint32(12, fullMode, Endian.little);
}

void _removeLegacyMeta(Pointer<Utf8> path, Pointer<Utf8> legacyName) {
  // TODO(#24): Drop legacy `com.flul.meta` cleanup.
  final removexattr = _removexattr;
  if (removexattr == null) return;
  removexattr(path.cast(), legacyName.cast(), _xattrNoFollow);
}

/// Updates or removes stale metadata when a host `chmod(guestMode)` succeeded
/// on an entry that previously carried `com.lollipopkit.iul.meta` / `com.flul.meta`
/// (e.g. an upper OCI layer changing a directory's mode).
void _syncMetaAfterChmod(
  Pointer<Utf8> path,
  int guestMode, {
  required FileSystemEntityType type,
}) {
  final setxattr = _setxattr;
  final removexattr = _removexattr;
  final chmod = _chmod;
  if (setxattr == null || removexattr == null || chmod == null) return;

  final minHost = type == FileSystemEntityType.directory ? 0x1C0 : 0x180;
  final hostMode = (guestMode & _rwxMask) | minHost;
  final widened = hostMode != (guestMode & _rwxMask);
  if (widened && chmod(path.cast(), hostMode) != 0) return;

  final name = _metaXattrName.toNativeUtf8();
  final legacyName = _legacyMetaXattrName.toNativeUtf8();
  final buf = malloc<Uint8>(_metaByteLength);
  try {
    final existing = _readMeta(path, name, legacyName, buf);
    if (!existing.found) {
      if (widened) chmod(path.cast(), guestMode);
      return;
    }
    final hasOwner = existing.uid != _metaUnset || existing.gid != _metaUnset;
    if (!hasOwner) {
      removexattr(path.cast(), name.cast(), _xattrNoFollow);
      _removeLegacyMeta(path, legacyName);
      if (widened) chmod(path.cast(), guestMode);
      return;
    }
    final special = guestMode & _specialBits;
    _encodeMeta(
      buf,
      uid: existing.uid,
      gid: existing.gid,
      specialBits: special == 0 ? _metaUnset : special,
      fullMode: widened ? guestMode : _metaUnset,
    );
    if (setxattr(
          path.cast(),
          name.cast(),
          buf.cast(),
          _metaByteLength,
          0,
          _xattrNoFollow,
        ) ==
        0) {
      _removeLegacyMeta(path, legacyName);
    } else if (widened) {
      chmod(path.cast(), guestMode);
    }
  } finally {
    malloc.free(name);
    malloc.free(legacyName);
    malloc.free(buf);
  }
}

/// Writes the 16-byte `com.lollipopkit.iul.meta` record shared with `iul`'s
/// `realfs`: four little-endian `u32` words `[uid, gid, special_bits, full_mode]`,
/// preserving any existing 12- or 16-byte metadata fields (including legacy
/// `com.flul.meta`).
///
/// Never follows symlinks or writes mode metadata onto symlinks. On entries
/// lacking host owner rw/rwx (`0000`, `0200`, `0444`, `0555`, or `0600` dirs),
/// widens to host `| 0o600` (files) / `| 0o700` (dirs) before reading existing
/// xattrs, keeps that host invariant on success, and rolls back on failure.
bool _recordGuestMeta(
  Pointer<Utf8> path,
  int bits, {
  int? fullMode,
  String? rawPath,
}) {
  final setxattr = _setxattr;
  final chmod = _chmod;
  if (setxattr == null || chmod == null) return false;
  final pathString = rawPath ?? path.toDartString();
  final type = FileSystemEntity.typeSync(pathString, followLinks: false);
  if (type == FileSystemEntityType.notFound ||
      type == FileSystemEntityType.link) {
    return false;
  }
  final stat = FileStat.statSync(pathString);
  if (stat.type == FileSystemEntityType.notFound) {
    return false;
  }
  final origMode = stat.mode & _permMask;
  final minHost = type == FileSystemEntityType.directory ? 0x1C0 : 0x180;
  final widenedMode = (origMode & _rwxMask) | minHost;
  final widened = (origMode & minHost) != minHost;
  if (widened && chmod(path.cast(), widenedMode) != 0) {
    return false;
  }

  final name = _metaXattrName.toNativeUtf8();
  final legacyName = _legacyMetaXattrName.toNativeUtf8();
  final buf = malloc<Uint8>(_metaByteLength);
  try {
    final existing = _readMeta(path, name, legacyName, buf);
    final int specialOut;
    final int fullOut;
    if (fullMode != null) {
      final targetFull = fullMode & _permMask;
      final targetSpecial = targetFull & _specialBits;
      specialOut = targetSpecial == 0 ? _metaUnset : targetSpecial;
      fullOut = targetFull;
    } else {
      final targetSpecial = bits & _specialBits;
      specialOut = targetSpecial == 0 ? _metaUnset : targetSpecial;
      if (existing.fullMode != _metaUnset) {
        fullOut = (existing.fullMode & _rwxMask) | targetSpecial;
      } else if (widened) {
        fullOut = (origMode & _rwxMask) | targetSpecial;
      } else {
        fullOut = _metaUnset;
      }
    }
    _encodeMeta(
      buf,
      uid: existing.uid,
      gid: existing.gid,
      specialBits: specialOut,
      fullMode: fullOut,
    );
    // `XATTR_NOFOLLOW`: the entry itself, as `realfs` reads it.
    final ok =
        setxattr(
          path.cast(),
          name.cast(),
          buf.cast(),
          _metaByteLength,
          0,
          _xattrNoFollow,
        ) ==
        0;
    if (ok) {
      _removeLegacyMeta(path, legacyName);
      return true;
    }
    if (widened) {
      chmod(path.cast(), origMode);
    }
    return false;
  } finally {
    malloc.free(name);
    malloc.free(legacyName);
    malloc.free(buf);
  }
}

@visibleForTesting
bool recordSpecialBitsForTest(String path, int bits, {int? fullMode}) {
  final pointer = path.toNativeUtf8();
  try {
    return _recordGuestMeta(pointer, bits, fullMode: fullMode, rawPath: path);
  } finally {
    malloc.free(pointer);
  }
}

final _getxattr = () {
  if (!Platform.isIOS && !Platform.isMacOS) return null;
  try {
    return DynamicLibrary.process().lookupFunction<
      IntPtr Function(
        Pointer<Char>,
        Pointer<Char>,
        Pointer<Void>,
        Size,
        Uint32,
        Int,
      ),
      int Function(Pointer<Char>, Pointer<Char>, Pointer<Void>, int, int, int)
    >('getxattr');
  } catch (_) {
    return null;
  }
}();

final _setxattr = () {
  if (!Platform.isIOS && !Platform.isMacOS) return null;
  try {
    return DynamicLibrary.process().lookupFunction<
      Int Function(
        Pointer<Char>,
        Pointer<Char>,
        Pointer<Void>,
        Size,
        Uint32,
        Int,
      ),
      int Function(Pointer<Char>, Pointer<Char>, Pointer<Void>, int, int, int)
    >('setxattr');
  } catch (_) {
    return null;
  }
}();

final _removexattr = () {
  if (!Platform.isIOS && !Platform.isMacOS) return null;
  try {
    return DynamicLibrary.process().lookupFunction<
      Int Function(Pointer<Char>, Pointer<Char>, Int),
      int Function(Pointer<Char>, Pointer<Char>, int)
    >('removexattr');
  } catch (_) {
    return null;
  }
}();

/// `link`, for the same reason [chmodGuestFile] exists: `dart:io` offers only
/// symbolic links, and a rootfs is full of hard ones.
///
/// Ubuntu 26.04 ships uutils coreutils as one 10 MB multi-call binary with 115
/// hard links pointing at it, and Perl adds another. Turning those into copies
/// would cost a gigabyte; turning them into symlinks is what the tar reader
/// already did by accident, and it produced links pointing nowhere — see the
/// unpacking code. A real hard link is what the archive asked for and costs
/// nothing.
///
/// Returns whether it worked. Failure is worth handling rather than throwing:
/// the caller has a correct fallback, and a system missing `ls` is worse than
/// one whose `ls` is a symlink.
bool linkGuestFile(String target, String path) {
  final link = _link;
  if (link == null) return false;
  final targetPtr = target.toNativeUtf8();
  final pathPtr = path.toNativeUtf8();
  try {
    return link(targetPtr.cast(), pathPtr.cast()) == 0;
  } catch (_) {
    return false;
  } finally {
    malloc.free(targetPtr);
    malloc.free(pathPtr);
  }
}

final _link = () {
  try {
    return DynamicLibrary.process().lookupFunction<
      Int Function(Pointer<Char>, Pointer<Char>),
      int Function(Pointer<Char>, Pointer<Char>)
    >('link');
  } catch (_) {
    return null;
  }
}();

final _chmod = () {
  try {
    final process = DynamicLibrary.process();
    // `mode_t` is `uint16_t` on Darwin and `unsigned int` everywhere else this
    // ships, and the lookup has to name the width the call will actually use.
    if (Platform.isIOS || Platform.isMacOS) {
      return process.lookupFunction<
        Int Function(Pointer<Char>, Uint16),
        int Function(Pointer<Char>, int)
      >('chmod');
    }
    return process.lookupFunction<
      Int Function(Pointer<Char>, UnsignedInt),
      int Function(Pointer<Char>, int)
    >('chmod');
  } catch (_) {
    return null;
  }
}();

/// Writes [content] to [file] and assigns [mode] if [file] did not exist yet,
/// preventing host `umask(0)` (set by `become_first_process`) from leaving new
/// guest files world-writable (`0666`).
Future<void> writeGuestTextFile(
  File file,
  String content, {
  int mode = 0x1A4,
}) async {
  final existed = await file.exists();
  await file.writeAsString(content);
  if (!existed) chmodGuestFile(file.path, mode);
}

/// Repairs guest directory modes on an existing rootfs so `/` is `0755` (not
/// `0777` from host `umask(0)`) and `/tmp` + `/var/tmp` are `01777`.
void repairGuestModes(String root) {
  if (FileSystemEntity.typeSync(root, followLinks: false) ==
      FileSystemEntityType.directory) {
    if ((FileStat.statSync(root).mode & 0xfff) == 0x1ff) {
      chmodGuestFile(root, 0x1ED);
    }
  }
  for (final rel in const ['tmp', 'var/tmp']) {
    final dir =
        '$root${Platform.pathSeparator}${rel.replaceAll('/', Platform.pathSeparator)}';
    if (FileSystemEntity.typeSync(dir, followLinks: false) ==
        FileSystemEntityType.directory) {
      chmodGuestFile(dir, 0x3FF);
    }
  }
}
