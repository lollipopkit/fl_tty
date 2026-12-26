/// The two files a freshly unpacked Linux system needs before its package
/// manager works, and the settings that decide what goes in them.
///
/// Shared by both platforms rather than owned by either, because what they
/// share is the tarball: Android and iOS download the same rootfs and check it
/// against the same digest. Kept apart they drifted — Android seeded both and
/// iOS seeded neither, so `apk` on a phone worked and `apk` on an iPad reported
/// every package as missing, which reads as a broken mirror rather than a
/// missing resolver.
library;

import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/src/rootfs/guest_mode.dart';
import 'package:fl_tty/src/rootfs/guest_path.dart';
import 'package:fl_tty/src/rootfs/linux_distro.dart';
import 'package:fl_tty/src/rootfs/rootfs_manifest.dart';
import 'package:fl_tty/src/config.dart';

export 'package:fl_tty/src/rootfs/guest_mode.dart';

/// Which profile the app opens a terminal in, by `LinuxProfile.id`.
///
/// A profile and not a distribution: two Alpines side by side are two profiles
/// of one distribution, so the distribution cannot be what identifies either.
/// Empty until something is chosen, which the platform layer reads as "the
/// first one there is".
String linuxProfileId() => FlTty.settings.profile;

void clearLinuxProfileSelection(String id) {
  if (linuxProfileId() == id) FlTty.settings.profile = '';
}

/// Which distribution a *new* profile would be of.
LinuxDistro linuxDistro() => LinuxDistro.fromName(FlTty.settings.distro);

/// Where [distro] is fetched from, without a trailing slash so a caller can
/// join a path onto it.
///
/// A setting because the official mirror is not reachable from every network,
/// and every mirror of one distribution carries the same tree under the same
/// layout.
///
/// It decides where the bytes come from and not which bytes are accepted: the
/// release is pinned and its digest checked by the caller that downloads it,
/// and the package manager verifies each package against the keys in the
/// rootfs. A mirror serving something else fails both of those, not this.
///
/// Per distribution, because a mirror of one is not a mirror of another — held
/// as a map so that switching away and back does not quietly drop what was
/// typed.
///
/// Falls back rather than throws. What is stored is whatever a text field last
/// held, and a system that will not install because a setting is malformed is
/// worse than one installed from the default.
///
/// [distro] is required. It used to default to [linuxDistro] — the
/// distribution of the *next* install — and a settings row that left it out
/// showed the last-added distribution's mirror while its dialog edited the
/// selected system's.
String linuxMirror(LinuxDistro distro) {
  final raw = (FlTty.settings.mirrors[distro.id] ?? '').trim();
  if (!isMirrorValid(raw)) return distro.defaultMirror;
  return raw.endsWith('/') ? raw.substring(0, raw.length - 1) : raw;
}

/// Records [mirror] as [distro]'s, or forgets it when [mirror] is empty.
///
/// Empty rather than a separate reset: a field cleared to nothing is how
/// someone asks for the default back, and storing the default verbatim would
/// pin it against a future release that moves it.
void setLinuxMirror(LinuxDistro distro, String mirror) {
  final next = Map<String, String>.from(FlTty.settings.mirrors);
  if (mirror.trim().isEmpty) {
    next.remove(distro.id);
  } else {
    next[distro.id] = mirror.trim();
  }
  FlTty.settings.mirrors = next;
}

/// Whether [value] is a URL a mirror could be at.
///
/// What the settings page refuses, and what [linuxMirror] falls back from.
/// `http` is allowed beside `https` because some mirrors are only reachable
/// that way, and neither the tarball's digest nor the package signatures depend
/// on the transport.
bool isMirrorValid(String value) {
  final url = Uri.tryParse(value);
  return url != null &&
      url.hasAuthority &&
      (url.isScheme('http') || url.isScheme('https'));
}

/// The resolvers to write into the guest's `/etc/resolv.conf`.
///
/// Not per distribution: this is the network the device is on, and every
/// distribution reads the same file. A setting for the same reason the mirror
/// is one, and with less to go on when it is wrong — a package manager reports
/// a resolver it cannot reach as a temporary error against the *mirror*, so the
/// address that is actually failing is never named.
List<String> linuxNameservers() {
  final chosen = parseNameservers(FlTty.settings.dns);
  return chosen.isEmpty ? parseNameservers(FlTty.defaultDns) : chosen;
}

/// The addresses in [value], which is whatever was typed into a text field —
/// commas, spaces or newlines between them.
///
/// Anything that is not an IP address is dropped. `resolv.conf` takes addresses
/// only, and a resolver library reads a name there as a resolver at an address
/// it can never reach — so a hostname typed here would fail as a timeout rather
/// than as the mistake it is.
List<String> parseNameservers(String value) => value
    .split(RegExp(r'[\s,;]+'))
    .where((e) => e.isNotEmpty && InternetAddress.tryParse(e) != null)
    .toList();

/// Where a system records the shell its terminals start with.
///
/// Inside the guest, not in the app's settings, and that is the whole point:
/// it makes one file the answer for both sides. The app writes it from the
/// settings page and reads it when opening a terminal; `chsh` inside the guest
/// writes the same file. Two stores would have meant two answers and a rule
/// about which wins.
///
/// Per system rather than one for all of them, which falls out of the same
/// choice: a shell is a path to a file inside one tree, and `/usr/bin/fish`
/// being installed in one says nothing about another.
String get shellConfPath => 'etc/${FlTty.brand}/shell';

/// The default interactive shell for [root]: `/bin/bash` (or `/usr/bin/bash`)
/// when present in the guest, falling back to [FlTty.defaultShell] (`/bin/sh`).
String preferredDefaultShell(String? root) {
  if (root != null) {
    for (final candidate in const ['/bin/bash', '/usr/bin/bash']) {
      if (FileSystemEntity.typeSync(
            root.joinPath(candidate.substring(1)),
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        return candidate;
      }
    }
  }
  return FlTty.defaultShell;
}

/// What an interactive terminal in [root] runs.
///
/// The guest has no `login` and nothing in it reads `/etc/passwd`, so this file
/// is the only thing that decides — which is also why Alpine shipping no `chsh`
/// does not come into it, and why the `chsh` this app puts in the guest can be
/// a shell script.
///
/// **Interactive only.** A one-shot command keeps `/bin/sh`, because the app
/// and the Agent write POSIX and parse what comes back: `fish` is not a POSIX
/// shell, so a status script or an `&&` run through the user's choice would
/// fail in ways that read as the remote host being broken.
///
/// Read at the moment a terminal opens rather than from anything cached, so a
/// `chsh` run in the guest a second ago is in force now.
String linuxShell(String? root) {
  final fallback = preferredDefaultShell(root);
  if (root == null) return fallback;
  try {
    final raw = File(root.joinPath(shellConfPath)).readAsStringSync().trim();
    return isShellPathValid(raw) ? raw : fallback;
  } catch (_) {
    // Absent, unreadable, whatever: fall back to the guest's default shell.
    return fallback;
  }
}

/// Records [shell] as [root]'s, or restores the default when it is empty.
Future<void> setLinuxShell(String root, String shell) async {
  final file = await rootfsFileForWrite(root, '/$shellConfPath');
  final chosen = shell.trim();
  await writeGuestTextFile(
    file,
    '${isShellPathValid(chosen) ? chosen : preferredDefaultShell(root)}\n',
  );
}

/// Whether [value] could name a shell inside the guest.
///
/// A guest-absolute path and nothing else. Anything relative would be resolved
/// against a working directory the session has not got yet, and the engine
/// would answer `ENOENT` from inside `sbm_iul_open` — a terminal that opens and
/// dies with the reason nowhere on screen.
bool isShellPathValid(String value) =>
    value.startsWith('/') && !value.contains(RegExp(r'\s'));

/// Whether [root] holds a file at the guest path [shell].
///
/// Checked before the setting is stored rather than after a terminal fails to
/// open. Under `realfs` the guest's `/bin/fish` really is `<root>/bin/fish` on
/// the host, so this is one `stat` — and links are not followed for the reason
/// the rootfs readiness check does not follow them.
Future<bool> shellExistsIn(String root, String shell) async {
  if (!isShellPathValid(shell)) return false;
  final type = await FileSystemEntity.type(
    root.joinPath(shell.substring(1)),
    followLinks: false,
  );
  return type != FileSystemEntityType.notFound;
}

/// A `chsh` for a system that has not got one.
///
/// Alpine ships none — it is in `shadow`, which a minirootfs does not carry —
/// and installing the real one would not help: it edits `/etc/passwd`, and
/// nothing in this guest reads that. There is no `login` here. What decides is
/// [shellConfPath], so a stand-in that writes that file does the job the real
/// one is reached for, and does it in a shell script.
///
/// At `/usr/local/bin`, which comes before `/usr/bin` in the PATH the engine
/// sets. So it also shadows the real `chsh` for anyone who installs `shadow`
/// afterwards — which is the outcome to want, since that one would edit a file
/// with no readers and report success.
const _chshVersion = 2;

String _chshScript(String defaultShell) =>
    '''
#!/bin/sh
# ${FlTty.brand}-chsh v$_chshVersion
#
# Rewritten by ${FlTty.appName} when the version above changes. Local edits do not
# survive that; the file it writes, $shellConfPath, is yours.
set -e

conf=/$shellConfPath
usage() {
	echo "usage: chsh [-s SHELL] [-l]" >&2
	echo "       ${FlTty.appName}'s chsh. It sets the shell new terminals open with," >&2
	echo "       by writing \$conf. Nothing here reads /etc/passwd." >&2
	exit 2
}

current() {
	if [ -r "\$conf" ]; then head -n1 "\$conf"; else echo "$defaultShell"; fi
}

case "\$1" in
	"") echo "\$(current)"; exit 0 ;;
	-l|--list-shells)
		if [ -r /etc/shells ]; then grep -v '^#' /etc/shells | grep -v '^\$'; fi
		exit 0 ;;
	-s|--shell) ;;
	*) usage ;;
esac

shell="\$2"
[ -n "\$shell" ] || usage
case "\$shell" in
	/*) ;;
	*) echo "chsh: needs an absolute path: \$shell" >&2; exit 1 ;;
esac
[ -x "\$shell" ] || { echo "chsh: not executable: \$shell" >&2; exit 1; }

mkdir -p "\$(dirname "\$conf")"
printf '%s\\n' "\$shell" > "\$conf"
echo "chsh: \$shell — takes effect in the next terminal, not this one."
''';

/// Writes the stand-in, and the file it edits.
///
/// [force] false leaves both alone when they are there and current — the
/// startup path, which repairs a system unpacked before either existed. The
/// script is rewritten when its version moved, so a fix to it reaches systems
/// already installed; the shell file never is, because that one is the user's.
Future<void> seedChsh(String root, {bool force = false}) async {
  final defaultShell = preferredDefaultShell(root);
  final conf = File(root.joinPath(shellConfPath));
  final script = await rootfsFileForWrite(root, '/usr/local/bin/chsh');
  var scriptVersionChanged = false;
  if (!force && await script.exists()) {
    final head = await _readHead(script);
    if (!head.contains('# ${FlTty.brand}-chsh v$_chshVersion')) {
      if (!head.contains('# ${FlTty.brand}-chsh v')) {
        if (!await conf.exists()) {
          await setLinuxShell(root, defaultShell);
        }
        return;
      }
      scriptVersionChanged = true;
    }
  }

  if (force || !await conf.exists()) {
    await setLinuxShell(root, defaultShell);
  } else if (scriptVersionChanged && defaultShell != FlTty.defaultShell) {
    try {
      if ((await conf.readAsString()).trim() == FlTty.defaultShell) {
        await setLinuxShell(root, defaultShell);
      }
    } catch (_) {}
  }

  if (force || scriptVersionChanged || !await script.exists()) {
    await script.writeAsString(_chshScript(defaultShell));
    chmodGuestFile(script.path, 0x1ED); // 0755
  }
}

/// Enough of [file] to find the marker in, or empty when it cannot be read.
///
/// The marker is the script's second line, so a few kilobytes settle it. Read
/// this way rather than with `readAsString` because of the case the caller
/// goes on to handle: `apk add shadow` puts a compiled `chsh` at that path,
/// and decoding one strictly throws — out of a function that runs while the
/// app is starting, before the check that would have said to leave it alone.
///
/// Empty is the safe answer. It contains no marker, so the caller reads the
/// file as somebody else's and does not touch it.
Future<String> _readHead(File file) async {
  try {
    final handle = await file.open();
    try {
      return const Utf8Decoder(
        allowMalformed: true,
      ).convert(await handle.read(4096));
    } finally {
      await handle.close();
    }
  } catch (_) {
    return '';
  }
}

/// A resolver, because a minirootfs ships without `/etc/resolv.conf` and
/// neither platform exposes one a guest can read.
///
/// [overwrite] false writes only when there is none — the install path, and the
/// startup path that repairs a system unpacked before any of this existed. A
/// guest whose owner has since pointed it at their own resolver by editing the
/// file, or by what keeps it for them (`resolvconf` makes it a link), is not one
/// to overwrite behind their back. The settings page passes true, because there
/// the owner is the one asking.
///
/// [nameservers] rather than reading the setting here: what this does is write
/// a file, and a function that writes a file is worth being able to call
/// without a database behind it.
Future<void> seedResolvConf(
  String root, {
  required List<String> nameservers,
  bool overwrite = false,
}) async {
  // Before the link is replaced, which the file for writing is made by.
  if (!overwrite && await _namesResolver(root)) return;
  final conf = await rootfsFileForWrite(
    root,
    '/etc/resolv.conf',
    replaceFinalSymlink: true,
  );
  await writeGuestTextFile(
    conf,
    nameservers.map((e) => 'nameserver $e\n').join(),
  );
}

/// Whether the guest under [root] has a resolver, in the file itself or in the
/// one it is a link to.
Future<bool> _namesResolver(String root) async {
  var guest = '/etc/resolv.conf';
  final file = '$root$guest';
  if (await FileSystemEntity.isLink(file)) {
    final target = await Link(file).target();
    // The guest's, whose root is not this process's.
    guest = target.startsWith('/') ? target : '/etc/$target';
  }
  final host = await resolveWithinRoot(root, guest);
  if (host == null) return false;
  final content = await _readHead(File(host));
  return content
      .split('\n')
      .any((line) => line.trimLeft().startsWith('nameserver'));
}

/// Where the package manager looks, pinned to the branch the rootfs came from.
///
/// The tarball does ship this file, and with the default mirror in it. Written
/// anyway, because what is being pinned is that the rootfs and the packages
/// come from one branch — a rootfs installing packages built for another is how
/// a distribution breaks — and that has to hold whatever a future tarball
/// defaults to.
///
/// [distro] decides both the path and the format; [mirror] is passed in for the
/// reason [seedResolvConf] takes its nameservers.
Future<void> seedRepositories(
  String root, {
  required LinuxDistro distro,
  required String mirror,
  RootfsRelease? release,
}) async {
  // Ubuntu base tarballs ship without `ca-certificates`, so apt cannot verify
  // HTTPS mirrors on a fresh install; use HTTP until CA certs are present.
  var effectiveMirror = mirror;
  if (distro == LinuxDistro.ubuntu &&
      effectiveMirror.startsWith('https://') &&
      !File(root.joinPath('etc/ssl/certs/ca-certificates.crt')).existsSync()) {
    effectiveMirror = 'http://${effectiveMirror.substring('https://'.length)}';
  }
  // The release decides the branch, and the branch is what the package
  // manager reads as its own: writing `resolute` into a 24.04 tree would have
  // apt fetching one release's packages into another's filesystem.
  final repo = distro.repositories(effectiveMirror, release: release);
  final file = await rootfsFileForWrite(root, '/${repo.path}');
  await writeGuestTextFile(file, repo.content);
}

const _commentedBashCompletion = '''
#if ! shopt -oq posix; then
#  if [ -f /usr/share/bash-completion/bash_completion ]; then
#    . /usr/share/bash-completion/bash_completion
#  elif [ -f /etc/bash_completion ]; then
#    . /etc/bash_completion
#  fi
#fi''';

const _enabledBashCompletion = '''
if ! shopt -oq posix; then
  if [ -f /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
  elif [ -f /etc/bash_completion ]; then
    . /etc/bash_completion
  fi
fi''';

/// Uncomments the default bash-completion hook in `/etc/bash.bashrc` so
/// installing `bash-completion` enables full tab completion in interactive
/// shells without manual editing.
Future<void> seedBashCompletion(String root) async {
  final bashrc = File(root.joinPath('etc/bash.bashrc'));
  if (!await bashrc.exists()) return;
  try {
    final content = await bashrc.readAsString();
    if (!content.contains(_commentedBashCompletion)) return;
    final target = await rootfsFileForWrite(root, '/etc/bash.bashrc');
    await target.writeAsString(
      content.replaceFirst(_commentedBashCompletion, _enabledBashCompletion),
    );
  } catch (_) {}
}

/// Ensures `/etc/hostname` and `/etc/hosts` resolve [hostname] locally so tools
/// like `sudo`, `hostname -f`, and local services do not stall or warn.
Future<void> seedHostsAndHostname(String root, {String? hostname}) async {
  final name = (hostname ?? FlTty.brand).trim();
  if (name.isEmpty) return;
  try {
    final safeHostname = await resolveWithinRoot(root, '/etc/hostname');
    final currentName =
        safeHostname != null && await File(safeHostname).exists()
        ? (await File(safeHostname).readAsString()).trim()
        : '';
    if (currentName.isEmpty) {
      final target = await rootfsFileForWrite(
        root,
        '/etc/hostname',
        replaceFinalSymlink: true,
      );
      await writeGuestTextFile(target, '$name\n');
    }

    final safeHosts = await resolveWithinRoot(root, '/etc/hosts');
    final existing = safeHosts != null && await File(safeHosts).exists()
        ? await File(safeHosts).readAsString()
        : '';
    final tokenPattern = RegExp('(^|\\s)${RegExp.escape(name)}(\\s|\$)');
    final hasEntry = existing.split('\n').any((line) {
      final idx = line.indexOf('#');
      final active = idx >= 0 ? line.substring(0, idx) : line;
      return tokenPattern.hasMatch(active);
    });
    if (existing.isEmpty) {
      final target = await rootfsFileForWrite(
        root,
        '/etc/hosts',
        replaceFinalSymlink: true,
      );
      await writeGuestTextFile(
        target,
        '127.0.0.1\tlocalhost $name\n'
        '::1\t\tlocalhost ip6-localhost ip6-loopback $name\n',
      );
    } else if (!hasEntry) {
      final target = await rootfsFileForWrite(
        root,
        '/etc/hosts',
        replaceFinalSymlink: true,
      );
      final sep = existing.endsWith('\n') ? '' : '\n';
      await target.writeAsString('$existing${sep}127.0.0.1\t$name\n');
    }
  } catch (_) {}
}
