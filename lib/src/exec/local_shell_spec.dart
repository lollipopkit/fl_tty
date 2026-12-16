import 'dart:io';

/// Parsed executable and arguments for an interactive local terminal shell.
final class LocalShellSpec {
  const LocalShellSpec({
    required this.executable,
    this.arguments = const [],
  });

  final String executable;
  final List<String> arguments;

  /// Parses a user-supplied shell command string into an executable path and
  /// optional arguments.
  ///
  /// Handles three common forms safely across Windows and POSIX:
  /// 1. Unquoted paths containing spaces (e.g.
  ///    `C:\Program Files\PowerShell\7\pwsh.exe` or `...\pwsh`), detected via
  ///    [fileExists] and `PATHEXT` on Windows.
  /// 2. Unquoted paths containing spaces followed by arguments (e.g.
  ///    `C:\Program Files\Git\bin\bash.exe --login -i`), matched by longest
  ///    existing executable prefix.
  /// 3. Shell-quoted commands (e.g. `"C:\Program Files\Git\bin\bash.exe" -l`
  ///    or `/opt/homebrew/bin/zsh -l`).
  ///
  /// Returns `null` when [raw] is blank or has an unclosed quote / empty
  /// executable.
  static LocalShellSpec? parse(
    String raw, {
    bool? isWindows,
    Map<String, String>? environment,
    bool Function(String path)? fileExists,
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final win = isWindows ?? Platform.isWindows;
    final env = environment ?? Platform.environment;
    final exists =
        fileExists ?? ((p) => _defaultExecutableExists(p, isWindows: win));

    // Direct unquoted executable path (handles spaces in Windows/macOS paths
    // without forcing the user to quote them).
    if (!_hasQuotes(trimmed, isWindows: win) &&
        _matchFileWithPathExt(
              trimmed,
              isWindows: win,
              environment: env,
              fileExists: exists,
            ) !=
            null) {
      return LocalShellSpec(executable: trimmed);
    }

    // Unquoted path with spaces followed by arguments, e.g.
    // `C:\Program Files\Git\bin\bash.exe --login -i` or
    // `C:\Program Files\PowerShell\7\pwsh -NoLogo`.
    final startsWithQuote = win
        ? trimmed.startsWith('"')
        : (trimmed.startsWith('"') || trimmed.startsWith("'"));
    if (!startsWithQuote && trimmed.contains(' ')) {
      final split = _splitByLongestExistingFilePrefix(
        trimmed,
        isWindows: win,
        environment: env,
        fileExists: exists,
      );
      if (split != null) return split;
    }

    final tokens = tokenize(trimmed, isWindows: win);
    if (tokens == null || tokens.isEmpty) return null;
    final executable = tokens.first.trim();
    if (executable.isEmpty) return null;
    return LocalShellSpec(
      executable: executable,
      arguments: List<String>.unmodifiable(tokens.skip(1)),
    );
  }

  /// Splits [input] into command-line tokens respecting quotes. Returns `null`
  /// if quotes are unbalanced.
  ///
  /// On Windows, double quotes and preceding backslashes follow standard
  /// MSVCRT `CommandLineToArgvW` rules (`2n` backslashes + `"` toggles quote
  /// state and emits `n` backslashes; `2n+1` backslashes + `"` emits `n`
  /// backslashes + literal `"`; other backslashes are preserved verbatim).
  static List<String>? tokenize(String input, {bool? isWindows}) {
    final win = isWindows ?? Platform.isWindows;
    return win ? _tokenizeWindows(input) : _tokenizePosix(input);
  }

  /// Resolves [executable] to an existing executable file path either directly
  /// or via `PATH` (and `PATHEXT` on Windows). Returns `null` when not found.
  ///
  /// Relative paths containing separators (e.g. `./shell`, `bin/fish`) are
  /// normalized to absolute paths so starting the PTY in `homeDir` does not
  /// invalidate them.
  static String? resolveExecutable(
    String executable, {
    bool? isWindows,
    Map<String, String>? environment,
    bool Function(String path)? fileExists,
    String? workingDirectory,
  }) {
    final trimmed = executable.trim();
    if (trimmed.isEmpty) return null;

    final win = isWindows ?? Platform.isWindows;
    final env = environment ?? Platform.environment;
    final exists =
        fileExists ?? ((p) => _defaultExecutableExists(p, isWindows: win));

    final hasSeparator =
        trimmed.contains('/') ||
        (win && (trimmed.contains(r'\') || _hasWindowsDrivePrefix(trimmed)));

    if (hasSeparator) {
      final found = _matchFileWithPathExt(
        trimmed,
        isWindows: win,
        environment: env,
        fileExists: exists,
      );
      if (found == null) return null;
      return _normalizeIfRelative(
        found,
        isWindows: win,
        workingDirectory: workingDirectory,
        useHostFs: fileExists == null,
      );
    }

    final rawPath = envValue(env, 'PATH', caseInsensitive: win);
    if (rawPath == null || rawPath.isEmpty) return null;

    final sep = win ? ';' : ':';
    final pathSep = win ? r'\' : '/';
    for (final rawDir in rawPath.split(sep)) {
      var dir = rawDir.trim();
      if (dir.isEmpty) continue;
      if (dir.length >= 2 && dir.startsWith('"') && dir.endsWith('"')) {
        dir = dir.substring(1, dir.length - 1);
      }
      if (dir.isEmpty) continue;
      final joined = dir.endsWith('/') || dir.endsWith(r'\')
          ? '$dir$trimmed'
          : '$dir$pathSep$trimmed';
      final found = _matchFileWithPathExt(
        joined,
        isWindows: win,
        environment: env,
        fileExists: exists,
      );
      if (found != null) {
        return _normalizeIfRelative(
          found,
          isWindows: win,
          workingDirectory: workingDirectory,
          useHostFs: fileExists == null,
        );
      }
    }
    return null;
  }

  /// Formats this spec back into a command string that round-trips through
  /// [parse] regardless of whether the file still exists on disk.
  String toCommandLine({bool? isWindows}) {
    final win = isWindows ?? Platform.isWindows;
    final quotedExec = _quoteIfNeeded(executable, isWindows: win);
    if (arguments.isEmpty) return quotedExec;
    final parts = <String>[
      quotedExec,
      for (final arg in arguments) _quoteIfNeeded(arg, isWindows: win),
    ];
    return parts.join(' ');
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! LocalShellSpec) return false;
    if (executable != other.executable ||
        arguments.length != other.arguments.length) {
      return false;
    }
    for (var i = 0; i < arguments.length; i++) {
      if (arguments[i] != other.arguments[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(executable, Object.hashAll(arguments));

  @override
  String toString() => toCommandLine();
}

/// An interactive shell discovered on the local host.
final class DetectedLocalShell {
  const DetectedLocalShell({
    required this.name,
    required this.path,
    this.arguments = const [],
  });

  final String name;
  final String path;
  final List<String> arguments;

  LocalShellSpec get spec =>
      LocalShellSpec(executable: path, arguments: arguments);

  String get command => spec.toCommandLine();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DetectedLocalShell && name == other.name && spec == other.spec;

  @override
  int get hashCode => Object.hash(name, spec);
}

/// Discovers installed interactive shells on desktop platforms.
abstract final class LocalShellDetector {
  /// Returns installed interactive shells on the host machine, ordered by
  /// relevance and deduplicated.
  static List<DetectedLocalShell> detect({
    bool? isWindows,
    bool? isMacOS,
    bool? isLinux,
    bool? isAndroid,
    Map<String, String>? environment,
    bool Function(String path)? fileExists,
    String? Function(String path)? readFile,
    String Function(String path)? resolveLink,
  }) {
    final win = isWindows ?? Platform.isWindows;
    final mac = isMacOS ?? Platform.isMacOS;
    final linux = isLinux ?? Platform.isLinux;
    final android = isAndroid ?? Platform.isAndroid;
    if (android || (!win && !mac && !linux)) return const [];

    final env = environment ?? Platform.environment;
    final exists =
        fileExists ?? ((p) => _defaultExecutableExists(p, isWindows: win));
    final read = readFile ?? _defaultReadFile;

    if (win) {
      return _detectWindows(environment: env, fileExists: exists);
    }
    return _detectPosix(
      isMacOS: mac,
      environment: env,
      fileExists: exists,
      readFile: read,
      resolveLink: resolveLink ?? _defaultResolveLink,
    );
  }

  static List<DetectedLocalShell> _detectWindows({
    required Map<String, String> environment,
    required bool Function(String path) fileExists,
  }) {
    final results = <DetectedLocalShell>[];
    final seen = <String>{};

    void addIfFound(
      String candidate, {
      required String name,
      List<String> arguments = const [],
    }) {
      final resolved = LocalShellSpec.resolveExecutable(
        candidate,
        isWindows: true,
        environment: environment,
        fileExists: fileExists,
      );
      if (resolved == null) return;
      final normalized = _normalizeWindowsPath(resolved);
      if (!seen.add(normalized)) return;
      results.add(
        DetectedLocalShell(name: name, path: resolved, arguments: arguments),
      );
    }

    final programFiles =
        envValue(environment, 'ProgramFiles', caseInsensitive: true) ??
        r'C:\Program Files';
    final programFilesX86 =
        envValue(environment, 'ProgramFiles(x86)', caseInsensitive: true) ??
        r'C:\Program Files (x86)';
    final localAppData = envValue(
      environment,
      'LocalAppData',
      caseInsensitive: true,
    );
    final systemRoot =
        envValue(environment, 'SystemRoot', caseInsensitive: true) ??
        r'C:\Windows';
    final comspec = envValue(environment, 'COMSPEC', caseInsensitive: true);

    // 1. PowerShell 7+ (pwsh)
    addIfFound('pwsh.exe', name: 'PowerShell');
    addIfFound('$programFiles\\PowerShell\\7\\pwsh.exe', name: 'PowerShell');
    addIfFound(
      '$programFiles\\PowerShell\\7-preview\\pwsh.exe',
      name: 'PowerShell (Preview)',
    );
    addIfFound(
      '$programFilesX86\\PowerShell\\7\\pwsh.exe',
      name: 'PowerShell',
    );
    if (localAppData != null && localAppData.isNotEmpty) {
      addIfFound(
        '$localAppData\\Microsoft\\WindowsApps\\pwsh.exe',
        name: 'PowerShell',
      );
    }

    // 2. Windows PowerShell 5.x
    addIfFound(
      '$systemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
      name: 'Windows PowerShell',
    );
    addIfFound('powershell.exe', name: 'Windows PowerShell');

    // 3. Command Prompt
    if (comspec != null && comspec.isNotEmpty) {
      addIfFound(comspec, name: friendlyNameFor(comspec));
    }
    addIfFound('$systemRoot\\System32\\cmd.exe', name: 'Command Prompt');
    addIfFound('cmd.exe', name: 'Command Prompt');

    // 4. Git Bash
    const gitBashArgs = ['--login', '-i'];
    addIfFound(
      '$programFiles\\Git\\bin\\bash.exe',
      name: 'Git Bash',
      arguments: gitBashArgs,
    );
    addIfFound(
      '$programFilesX86\\Git\\bin\\bash.exe',
      name: 'Git Bash',
      arguments: gitBashArgs,
    );
    if (localAppData != null && localAppData.isNotEmpty) {
      addIfFound(
        '$localAppData\\Programs\\Git\\bin\\bash.exe',
        name: 'Git Bash',
        arguments: gitBashArgs,
      );
    }

    // 5. WSL
    addIfFound('$systemRoot\\System32\\wsl.exe', name: 'WSL');
    addIfFound('wsl.exe', name: 'WSL');

    // 6. Nushell
    addIfFound('nu.exe', name: 'Nushell');

    return results;
  }

  static List<DetectedLocalShell> _detectPosix({
    required bool isMacOS,
    required Map<String, String> environment,
    required bool Function(String path) fileExists,
    required String? Function(String path) readFile,
    required String Function(String path) resolveLink,
  }) {
    final results = <DetectedLocalShell>[];
    final seen = <String>{};

    void addIfExists(String candidate) {
      final trimmed = candidate.trim();
      if (trimmed.isEmpty || !trimmed.startsWith('/')) return;
      if (!fileExists(trimmed)) return;
      // Deduplicate usrmerge aliases (e.g. `/bin/bash` vs `/usr/bin/bash`)
      // while keeping distinct shell personalities (e.g. `/bin/sh` -> `dash`).
      final canonical = resolveLink(trimmed);
      final base = _basename(trimmed);
      if (!seen.add('$canonical\u0000$base')) return;
      results.add(
        DetectedLocalShell(name: friendlyNameFor(trimmed), path: trimmed),
      );
    }

    final envShell = environment['SHELL'];
    if (envShell != null && envShell.isNotEmpty) {
      addIfExists(envShell);
    }

    final etcShells = readFile('/etc/shells');
    if (etcShells != null) {
      for (final line in etcShells.split('\n')) {
        final trimmed = line.trim();
        if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
        addIfExists(trimmed);
      }
    }

    final common = isMacOS
        ? const [
            '/opt/homebrew/bin/zsh',
            '/opt/homebrew/bin/bash',
            '/opt/homebrew/bin/fish',
            '/opt/homebrew/bin/nu',
            '/usr/local/bin/zsh',
            '/usr/local/bin/bash',
            '/usr/local/bin/fish',
            '/usr/local/bin/nu',
            '/bin/zsh',
            '/bin/bash',
            '/bin/sh',
          ]
        : const [
            '/usr/bin/zsh',
            '/bin/zsh',
            '/usr/bin/bash',
            '/bin/bash',
            '/usr/bin/fish',
            '/usr/local/bin/fish',
            '/usr/bin/nu',
            '/usr/local/bin/nu',
            '/bin/sh',
          ];

    for (final path in common) {
      addIfExists(path);
    }

    return results;
  }

  /// Human-readable display name for a shell executable path.
  static String friendlyNameFor(String path) {
    final normalized = path.trim();
    if (normalized.isEmpty) return '';
    final base = _basename(normalized);
    final lower = base.toLowerCase();
    final lowerFull = normalized.toLowerCase();
    return switch (lower) {
      'pwsh' || 'pwsh.exe' => 'PowerShell',
      'powershell' || 'powershell.exe' => 'Windows PowerShell',
      'cmd' || 'cmd.exe' => 'Command Prompt',
      'wsl' || 'wsl.exe' => 'WSL',
      'bash.exe'
          when lowerFull.contains(r'\git\') || lowerFull.contains('/git/') =>
        'Git Bash',
      'zsh' || 'zsh.exe' => 'Zsh',
      'bash' || 'bash.exe' => 'Bash',
      'fish' || 'fish.exe' => 'Fish',
      'nu' || 'nu.exe' => 'Nushell',
      'sh' => 'sh',
      'dash' => 'dash',
      'ksh' => 'ksh',
      'tcsh' => 'tcsh',
      'csh' => 'csh',
      _ => base,
    };
  }
}

/// Reads [key] from [env], optionally matching keys case-insensitively
/// (required for Windows environment variables like `ComSpec` and `Path`).
String? envValue(
  Map<String, String> env,
  String key, {
  required bool caseInsensitive,
}) {
  final exact = env[key];
  if (exact != null) return exact;
  if (!caseInsensitive) return null;
  final target = key.toLowerCase();
  for (final entry in env.entries) {
    if (entry.key.toLowerCase() == target) return entry.value;
  }
  return null;
}

List<String>? _tokenizeWindows(String input) {
  final tokens = <String>[];
  final buf = StringBuffer();
  var hasToken = false;
  var inDoubleQuote = false;

  for (var i = 0; i < input.length; i++) {
    final ch = input[i];

    if (!inDoubleQuote && _isWhitespace(ch)) {
      if (hasToken) {
        tokens.add(buf.toString());
        buf.clear();
        hasToken = false;
      }
      continue;
    }

    if (ch == r'\') {
      var backslashes = 0;
      while (i < input.length && input[i] == r'\') {
        backslashes++;
        i++;
      }
      if (i < input.length && input[i] == '"') {
        buf.write(r'\' * (backslashes ~/ 2));
        if (backslashes.isOdd) {
          buf.write('"');
        } else {
          inDoubleQuote = !inDoubleQuote;
        }
        hasToken = true;
      } else {
        buf.write(r'\' * backslashes);
        hasToken = true;
        i--; // step back so outer loop visits input[i]
      }
      continue;
    }

    if (ch == '"') {
      inDoubleQuote = !inDoubleQuote;
      hasToken = true;
      continue;
    }

    buf.write(ch);
    hasToken = true;
  }

  if (inDoubleQuote) return null;
  if (hasToken) tokens.add(buf.toString());
  return tokens;
}

List<String>? _tokenizePosix(String input) {
  final tokens = <String>[];
  final buf = StringBuffer();
  var hasToken = false;
  String? quote;

  for (var i = 0; i < input.length; i++) {
    final ch = input[i];

    if (quote == null) {
      if (_isWhitespace(ch)) {
        if (hasToken) {
          tokens.add(buf.toString());
          buf.clear();
          hasToken = false;
        }
        continue;
      }
      if (ch == '"' || ch == "'") {
        quote = ch;
        hasToken = true;
        continue;
      }
      if (ch == r'\' && i + 1 < input.length) {
        buf.write(input[++i]);
        hasToken = true;
        continue;
      }
      buf.write(ch);
      hasToken = true;
      continue;
    }

    if (ch == quote) {
      quote = null;
      continue;
    }

    if (quote == '"' && ch == r'\' && i + 1 < input.length) {
      final next = input[i + 1];
      if (next == '"' || next == r'\' || next == r'$' || next == '`') {
        buf.write(next);
        i++;
        continue;
      }
    }

    buf.write(ch);
  }

  if (quote != null) return null;
  if (hasToken) tokens.add(buf.toString());
  return tokens;
}

bool _defaultExecutableExists(String path, {required bool isWindows}) {
  try {
    final stat = FileStat.statSync(path);
    if (stat.type != FileSystemEntityType.file) return false;
    if (isWindows) return true;
    // Require at least one execute bit (u/g/o) on POSIX.
    return (stat.mode & 0x49) != 0;
  } catch (_) {
    return false;
  }
}

String? _defaultReadFile(String path) {
  try {
    final file = File(path);
    if (!file.existsSync()) return null;
    return file.readAsStringSync();
  } catch (_) {
    return null;
  }
}

String _defaultResolveLink(String path) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } catch (_) {
    return path;
  }
}

String _basename(String path) {
  final parts = path.split(RegExp(r'[/\\]')).where((e) => e.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

bool _hasQuotes(String value, {required bool isWindows}) =>
    isWindows ? value.contains('"') : (value.contains('"') || value.contains("'"));

bool _isWhitespace(String ch) =>
    ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n';

bool _hasWindowsDrivePrefix(String path) =>
    path.length >= 2 &&
    path[1] == ':' &&
    ((path.codeUnitAt(0) >= 65 && path.codeUnitAt(0) <= 90) ||
        (path.codeUnitAt(0) >= 97 && path.codeUnitAt(0) <= 122));

bool _isAbsolutePath(String path, {required bool isWindows}) {
  if (!isWindows) return path.startsWith('/');
  if (path.startsWith(r'\\') || path.startsWith('//')) return true;
  return path.length >= 3 &&
      _hasWindowsDrivePrefix(path) &&
      (path[2] == r'\' || path[2] == '/');
}

String _normalizeIfRelative(
  String path, {
  required bool isWindows,
  required String? workingDirectory,
  required bool useHostFs,
}) {
  if (_isAbsolutePath(path, isWindows: isWindows)) return path;
  if (workingDirectory != null && workingDirectory.isNotEmpty) {
    final sep = isWindows ? r'\' : '/';
    final cleanDir = workingDirectory.endsWith('/') ||
            workingDirectory.endsWith(r'\')
        ? workingDirectory.substring(0, workingDirectory.length - 1)
        : workingDirectory;
    final cleanRel = path.startsWith('./') || path.startsWith(r'.\')
        ? path.substring(2)
        : path;
    return '$cleanDir$sep$cleanRel';
  }
  if (!useHostFs) return path;
  return File(path).absolute.path;
}

String _normalizeWindowsPath(String path) =>
    path.replaceAll('/', r'\').toLowerCase();

String? _matchFileWithPathExt(
  String candidate, {
  required bool isWindows,
  required Map<String, String> environment,
  required bool Function(String path) fileExists,
}) {
  if (fileExists(candidate)) return candidate;
  if (!isWindows) return null;

  final rawExt =
      envValue(environment, 'PATHEXT', caseInsensitive: true) ??
      '.COM;.EXE;.BAT;.CMD';
  final exts = <String>[
    for (final ext in rawExt.split(';'))
      if (ext.trim().isNotEmpty) ext.trim(),
  ];

  final baseLower = _basename(candidate).toLowerCase();
  for (final ext in exts) {
    if (baseLower.endsWith(ext.toLowerCase())) return null;
  }

  for (final ext in exts) {
    final lowerExt = '$candidate${ext.toLowerCase()}';
    if (fileExists(lowerExt)) return lowerExt;
    final withExt = '$candidate$ext';
    if (withExt != lowerExt && fileExists(withExt)) return withExt;
  }
  return null;
}

LocalShellSpec? _splitByLongestExistingFilePrefix(
  String input, {
  required bool isWindows,
  required Map<String, String> environment,
  required bool Function(String path) fileExists,
}) {
  for (var i = input.length - 1; i > 0; i--) {
    if (!_isWhitespace(input[i])) continue;
    final prefix = input.substring(0, i).trimRight();
    if (prefix.isEmpty) continue;
    if (_matchFileWithPathExt(
          prefix,
          isWindows: isWindows,
          environment: environment,
          fileExists: fileExists,
        ) ==
        null) {
      continue;
    }
    final rest = input.substring(i + 1).trim();
    if (rest.isEmpty) return LocalShellSpec(executable: prefix);
    final args = LocalShellSpec.tokenize(rest, isWindows: isWindows);
    if (args == null) return null;
    return LocalShellSpec(
      executable: prefix,
      arguments: List<String>.unmodifiable(args),
    );
  }
  return null;
}

String _quoteIfNeeded(String token, {required bool isWindows}) {
  final needsQuote =
      token.isEmpty ||
      token.contains(' ') ||
      token.contains('\t') ||
      token.contains('"') ||
      (!isWindows && (token.contains("'") || token.contains(r'\')));
  if (!needsQuote) return token;
  if (isWindows) {
    final buf = StringBuffer('"');
    var backslashes = 0;
    for (var i = 0; i < token.length; i++) {
      final ch = token[i];
      if (ch == r'\') {
        backslashes++;
      } else if (ch == '"') {
        buf.write(r'\' * (backslashes * 2 + 1));
        buf.write('"');
        backslashes = 0;
      } else {
        buf.write(r'\' * backslashes);
        backslashes = 0;
        buf.write(ch);
      }
    }
    buf.write(r'\' * (backslashes * 2));
    buf.write('"');
    return buf.toString();
  }
  final escaped = token
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll(r'$', r'\$')
      .replaceAll('`', r'\`');
  return '"$escaped"';
}
