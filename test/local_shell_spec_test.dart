import 'dart:io';

import 'package:fl_tty/fl_tty.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('LocalShellSpec.parse', () {
    test('returns null on blank input or unbalanced quotes', () {
      expect(LocalShellSpec.parse(''), isNull);
      expect(LocalShellSpec.parse('   \t '), isNull);
      expect(LocalShellSpec.parse('"unterminated', isWindows: true), isNull);
      expect(LocalShellSpec.parse("'unterminated", isWindows: false), isNull);
    });

    test('preserves unquoted Windows path containing spaces when file exists', () {
      const pwsh = r'C:\Program Files\PowerShell\7\pwsh.exe';
      final spec = LocalShellSpec.parse(
        pwsh,
        isWindows: true,
        fileExists: (p) => p == pwsh,
      );

      expect(spec, const LocalShellSpec(executable: pwsh));

      const apostrophePath = r"C:\Users\O'Brien\My Shells\pwsh.exe";
      expect(
        LocalShellSpec.parse(
          apostrophePath,
          isWindows: true,
          fileExists: (p) => p == apostrophePath,
        ),
        const LocalShellSpec(executable: apostrophePath),
      );
    });

    test(
      'splits unquoted Windows path containing spaces followed by arguments',
      () {
        const gitBash = r'C:\Program Files\Git\bin\bash.exe';
        final spec = LocalShellSpec.parse(
          '$gitBash --login -i',
          isWindows: true,
          fileExists: (p) => p == gitBash,
        );

        expect(
          spec,
          const LocalShellSpec(
            executable: gitBash,
            arguments: ['--login', '-i'],
          ),
        );
      },
    );

    test(
      'splits unquoted Windows path with spaces followed by quoted arguments',
      () {
        const gitBash = r'C:\Program Files\Git\bin\bash.exe';
        final spec = LocalShellSpec.parse(
          '$gitBash -c "echo hello world"',
          isWindows: true,
          fileExists: (p) => p == gitBash,
        );

        expect(
          spec,
          const LocalShellSpec(
            executable: gitBash,
            arguments: ['-c', 'echo hello world'],
          ),
        );
      },
    );

    test('preserves Windows backslashes inside double quotes', () {
      const cmd = r'"C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo -NoProfile';
      final spec = LocalShellSpec.parse(
        cmd,
        isWindows: true,
        fileExists: (_) => false,
      );

      expect(
        spec,
        const LocalShellSpec(
          executable: r'C:\Program Files\PowerShell\7\pwsh.exe',
          arguments: ['-NoLogo', '-NoProfile'],
        ),
      );
      expect(spec!.toCommandLine(isWindows: true), cmd);
    });

    test('round-trips Windows trailing backslashes and embedded quotes', () {
      const original = LocalShellSpec(
        executable: r'C:\Program Files\PowerShell\7\pwsh.exe',
        arguments: [
          '-WorkingDirectory',
          r'C:\Program Files\',
          '-Command',
          'echo "hello world"',
        ],
      );
      final encoded = original.toCommandLine(isWindows: true);
      final decoded = LocalShellSpec.parse(
        encoded,
        isWindows: true,
        fileExists: (_) => false,
      );
      expect(decoded, original);
    });

    test('quotes bare paths containing spaces or quotes for lossless round-trip', () {
      const winSpec = LocalShellSpec(
        executable: r'C:\Program Files\PowerShell\7\pwsh.exe',
      );
      final winEncoded = winSpec.toCommandLine(isWindows: true);
      expect(winEncoded, r'"C:\Program Files\PowerShell\7\pwsh.exe"');
      expect(
        LocalShellSpec.parse(
          winEncoded,
          isWindows: true,
          fileExists: (_) => false,
        ),
        winSpec,
      );

      const posixSpec = LocalShellSpec(
        executable: "/Users/o'reilly/bin/fish",
      );
      final posixEncoded = posixSpec.toCommandLine(isWindows: false);
      expect(
        LocalShellSpec.parse(
          posixEncoded,
          isWindows: false,
          fileExists: (_) => false,
        ),
        posixSpec,
      );
    });

    test('parses unquoted Windows path omitting .exe with arguments', () {
      const pwshExe = r'C:\Program Files\PowerShell\7\pwsh.exe';
      final spec = LocalShellSpec.parse(
        r'C:\Program Files\PowerShell\7\pwsh -NoLogo',
        isWindows: true,
        environment: const {'PATHEXT': '.COM;.EXE;.BAT;.CMD'},
        fileExists: (p) => p.toLowerCase() == pwshExe.toLowerCase(),
      );
      expect(
        spec,
        const LocalShellSpec(
          executable: r'C:\Program Files\PowerShell\7\pwsh',
          arguments: ['-NoLogo'],
        ),
      );
    });

    test('parses POSIX commands with escapes and quotes', () {
      final spec = LocalShellSpec.parse(
        r'/opt/my\ shells/zsh -l -c "echo hi"',
        isWindows: false,
        fileExists: (_) => false,
      );

      expect(
        spec,
        const LocalShellSpec(
          executable: '/opt/my shells/zsh',
          arguments: ['-l', '-c', 'echo hi'],
        ),
      );

      final roundTripped = LocalShellSpec.parse(
        spec!.toCommandLine(isWindows: false),
        isWindows: false,
        fileExists: (_) => false,
      );
      expect(roundTripped, spec);
    });
  });

  group('LocalShellSpec.resolveExecutable', () {
    test('resolves Windows executables via Path and PATHEXT', () {
      const pwsh = r'C:\Program Files\PowerShell\7\pwsh.exe';
      final env = {
        'Path': r'"C:\Program Files\PowerShell\7";C:\Windows\System32',
        'PATHEXT': '.COM;.EXE;.BAT;.CMD',
      };
      bool exists(String p) => p.toLowerCase() == pwsh.toLowerCase();

      expect(
        LocalShellSpec.resolveExecutable(
          'pwsh',
          isWindows: true,
          environment: env,
          fileExists: exists,
        ),
        pwsh,
      );
      expect(
        LocalShellSpec.resolveExecutable(
          'pwsh.exe',
          isWindows: true,
          environment: env,
          fileExists: exists,
        ),
        pwsh,
      );
      expect(
        LocalShellSpec.resolveExecutable(
          'missing-shell',
          isWindows: true,
          environment: env,
          fileExists: exists,
        ),
        isNull,
      );
    });

    test('appends PATHEXT for versioned executable names containing dots', () {
      const versioned = r'C:\Tools\pwsh-7.4.exe';
      expect(
        LocalShellSpec.resolveExecutable(
          r'C:\Tools\pwsh-7.4',
          isWindows: true,
          environment: const {'PATHEXT': '.COM;.EXE'},
          fileExists: (p) => p.toLowerCase() == versioned.toLowerCase(),
        ),
        versioned,
      );
    });

    test('normalizes relative paths with separators to absolute paths', () {
      expect(
        LocalShellSpec.resolveExecutable(
          './bin/custom-shell',
          isWindows: false,
          workingDirectory: '/Users/dev/project',
          fileExists: (p) => p == './bin/custom-shell',
        ),
        '/Users/dev/project/bin/custom-shell',
      );
    });

    test('rejects non-executable regular files on POSIX', () async {
      final dir = await Directory.systemTemp.createTemp('fl-tty-exec-perm-');
      try {
        final plain = File('${dir.path}/notes.txt')..writeAsStringSync('hi');
        expect(
          LocalShellSpec.resolveExecutable(plain.path, isWindows: false),
          isNull,
        );

        final script = File('${dir.path}/mysh')
          ..writeAsStringSync('#!/bin/sh\n');
        final chmod = await Process.run('chmod', ['+x', script.path]);
        expect(chmod.exitCode, 0);
        expect(
          LocalShellSpec.resolveExecutable(script.path, isWindows: false),
          script.path,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    }, skip: Platform.isWindows);

    test('resolves POSIX executables via PATH and absolute path', () {
      final env = {'PATH': '/opt/homebrew/bin:/usr/bin:/bin'};
      final files = {'/opt/homebrew/bin/fish', '/bin/zsh'};

      expect(
        LocalShellSpec.resolveExecutable(
          'fish',
          isWindows: false,
          environment: env,
          fileExists: files.contains,
        ),
        '/opt/homebrew/bin/fish',
      );
      expect(
        LocalShellSpec.resolveExecutable(
          '/bin/zsh',
          isWindows: false,
          environment: env,
          fileExists: files.contains,
        ),
        '/bin/zsh',
      );
      expect(
        LocalShellSpec.resolveExecutable(
          '/no/such/shell',
          isWindows: false,
          environment: env,
          fileExists: files.contains,
        ),
        isNull,
      );
    });
  });

  group('LocalShellDetector', () {
    test('detects and deduplicates Windows shells in priority order', () {
      final existing = <String>{
        r'C:\Program Files\PowerShell\7\pwsh.exe',
        r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe',
        r'C:\Windows\System32\cmd.exe',
        r'C:\Program Files\Git\bin\bash.exe',
        r'C:\Windows\System32\wsl.exe',
      };
      final existingLower = existing.map((e) => e.toLowerCase()).toSet();

      final detected = LocalShellDetector.detect(
        isWindows: true,
        isMacOS: false,
        isLinux: false,
        isAndroid: false,
        environment: {
          'ProgramFiles': r'C:\Program Files',
          'ProgramFiles(x86)': r'C:\Program Files (x86)',
          'SystemRoot': r'C:\Windows',
          'COMSPEC': r'C:\Windows\system32\cmd.exe',
          'Path': r'C:\Program Files\PowerShell\7;C:\Windows\System32',
        },
        fileExists: (p) => existingLower.contains(p.toLowerCase()),
      );

      expect(
        detected.map((e) => e.name).toList(),
        ['PowerShell', 'Windows PowerShell', 'Command Prompt', 'Git Bash', 'WSL'],
      );
      expect(
        detected.firstWhere((e) => e.name == 'Git Bash').arguments,
        ['--login', '-i'],
      );
    });

    test('detects POSIX shells from SHELL, /etc/shells, and common paths', () {
      final files = {
        '/opt/homebrew/bin/fish',
        '/bin/zsh',
        '/bin/bash',
        '/bin/sh',
      };

      final detected = LocalShellDetector.detect(
        isWindows: false,
        isMacOS: true,
        isLinux: false,
        isAndroid: false,
        environment: {'SHELL': '/bin/zsh'},
        fileExists: files.contains,
        readFile: (path) => path == '/etc/shells'
            ? '# list of acceptable shells\n/bin/bash\n/bin/zsh\n/bin/missing\n'
            : null,
      );

      expect(
        detected.map((e) => e.path).toList(),
        ['/bin/zsh', '/bin/bash', '/opt/homebrew/bin/fish', '/bin/sh'],
      );
      expect(
        detected.map((e) => e.name).toList(),
        ['Zsh', 'Bash', 'Fish', 'sh'],
      );
    });

    test(
      'deduplicates usrmerge Linux aliases while preserving distinct shell names',
      () {
        final files = {
          '/usr/bin/bash',
          '/bin/bash',
          '/usr/bin/dash',
          '/bin/sh',
        };
        String resolveLink(String p) => switch (p) {
          '/bin/bash' => '/usr/bin/bash',
          '/bin/sh' => '/usr/bin/dash',
          _ => p,
        };

        final detected = LocalShellDetector.detect(
          isWindows: false,
          isMacOS: false,
          isLinux: true,
          isAndroid: false,
          environment: {'SHELL': '/bin/bash'},
          fileExists: files.contains,
          readFile: (path) => path == '/etc/shells'
              ? '/bin/bash\n/usr/bin/bash\n/bin/sh\n/usr/bin/dash\n'
              : null,
          resolveLink: resolveLink,
        );

        expect(
          detected.map((e) => e.path).toList(),
          ['/bin/bash', '/bin/sh', '/usr/bin/dash'],
        );
      },
    );

    test('returns empty list on Android', () {
      final detected = LocalShellDetector.detect(
        isWindows: false,
        isMacOS: false,
        isLinux: false,
        isAndroid: true,
      );
      expect(detected, isEmpty);
    });
  });

  group('LocalShellBackend decoupling', () {
    late FlTtySettings prevSettings;

    setUp(() {
      prevSettings = FlTty.settings;
      FlTty.settings = MemoryTtySettings();
    });

    tearDown(() {
      FlTty.settings = prevSettings;
    });

    test('custom localShell updates interactive shellPath without changing execShellPath', () {
      final defaultExec = LocalShellBackend.execShellPath;
      (FlTty.settings as MemoryTtySettings).localShell =
          '/custom/bin/pwsh -NoLogo';

      expect(LocalShellBackend.shellPath, '/custom/bin/pwsh');
      expect(
        LocalShellBackend.resolveShellSpec(isAndroid: false),
        const LocalShellSpec(
          executable: '/custom/bin/pwsh',
          arguments: ['-NoLogo'],
        ),
      );
      expect(LocalShellBackend.execShellPath, defaultExec);
      if (!Platform.isWindows && !Platform.isAndroid) {
        expect(LocalShellBackend.execShellPath, '/bin/sh');
      }
      expect(
        LocalShellBackend.resolveShellSpec(isAndroid: true).executable,
        LocalShellBackend.defaultShellPath,
      );
    });

    test('openShell throws StateError immediately when backend is closed', () async {
      final backend = LocalShellBackend();
      backend.close();
      await expectLater(
        backend.openShell(width: 80, height: 24),
        throwsA(isA<StateError>()),
      );
    });

    test('buildPtyEnvironment preserves full Windows env with case-insensitive overrides', () {
      final env = buildPtyEnvironment(
        parent: const {
          'Path': r'C:\Windows\System32',
          'SystemRoot': r'C:\Windows',
          'USERPROFILE': r'C:\Users\Alice',
          'PSModulePath': r'C:\Program Files\PowerShell\Modules',
        },
        overrides: const {
          'PATH': r'C:\Custom;C:\Windows\System32',
          'TERM': 'xterm-direct',
        },
        isWindows: true,
      );

      expect(env['SystemRoot'], r'C:\Windows');
      expect(env['USERPROFILE'], r'C:\Users\Alice');
      expect(env['PSModulePath'], r'C:\Program Files\PowerShell\Modules');
      expect(env['PATH'], r'C:\Custom;C:\Windows\System32');
      expect(env.containsKey('Path'), isFalse);
      expect(env['TERM'], 'xterm-direct');
      expect(env['LANG'], 'en_US.UTF-8');
      expect(
        env.keys.toList(),
        ['LANG', 'PATH', 'PSModulePath', 'SystemRoot', 'TERM', 'USERPROFILE'],
      );
    });

    test('ProcessExec stays unaffected when interactive localShell is invalid', () async {
      (FlTty.settings as MemoryTtySettings).localShell =
          '/nonexistent/custom-shell --unsupported-flag';

      final result = await const ProcessExec().run('echo decoupled');
      expect(result.exitCode, 0);
      expect(result.stdout.trim(), 'decoupled');
    }, skip: Platform.isWindows);
  });
}
