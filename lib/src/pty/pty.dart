import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:fl_tty/src/pty/bindings_generated.dart' as native;
import 'package:meta/meta.dart';

final _init = () {
  return native.Dart_InitializeApiDL(NativeApi.initializeApiDLData);
}();

void _ensureInitialized() {
  if (_init != 0) {
    throw StateError('Failed to initialize native bindings');
  }
}

/// Pty represents a process running in a pseudo-terminal.
///
/// To create a Pty, use [Pty.start].
class Pty implements Finalizable {
  /// Lets go of a terminal whose isolate ends before it does (a hot restart, an
  /// Android engine torn down): nobody is left to read it, and what runs in it
  /// would wait for ever.
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<Void Function(Pointer<native.PtyHandle>)>>(
      native.pty_close,
    ).cast(),
  );

  final String executable;

  final List<String> arguments;

  /// Spawns a process in a pseudo-terminal. The arguments have the same meaning
  /// as in [Process.start].
  Pty.start(
    this.executable, {
    this.arguments = const [],
    String? workingDirectory,
    Map<String, String>? environment,
    int rows = 25,
    int columns = 80,
  }) {
    try {
      _ensureInitialized();

      final effectiveEnv = _buildEffectiveEnvironment(
        parent: Platform.environment,
        overrides: environment,
        isWindows: Platform.isWindows,
      );

      final allocatedStrings = <Pointer<Utf8>>[];
      Pointer<Utf8> allocUtf8(String value) {
        final ptr = value.toNativeUtf8();
        allocatedStrings.add(ptr);
        return ptr;
      }

      // build argv
      final argv = calloc<Pointer<Utf8>>(arguments.length + 2);
      final envp = calloc<Pointer<Utf8>>(effectiveEnv.length + 1);
      final options = calloc<native.PtyOptions>();
      try {
        (argv + 0).value = allocUtf8(executable);
        for (var i = 0; i < arguments.length; i++) {
          (argv + (i + 1)).value = allocUtf8(arguments[i]);
        }
        (argv + (arguments.length + 1)).value = nullptr;

        // build env
        var envIndex = 0;
        for (final entry in effectiveEnv.entries) {
          (envp + envIndex).value = allocUtf8('${entry.key}=${entry.value}');
          envIndex++;
        }
        (envp + effectiveEnv.length).value = nullptr;

        options.ref.rows = rows;
        options.ref.cols = columns;
        options.ref.executable = allocUtf8(executable).cast();
        options.ref.arguments = argv.cast();
        options.ref.environment = envp.cast();
        options.ref.stdout_port = _stdoutPort.sendPort.nativePort;
        options.ref.exit_port = _exitPort.sendPort.nativePort;

        if (workingDirectory != null) {
          options.ref.working_directory = allocUtf8(workingDirectory).cast();
        } else {
          options.ref.working_directory = nullptr;
        }

        _handle = native.pty_create(options);
      } finally {
        for (final ptr in allocatedStrings) {
          malloc.free(ptr);
        }
        calloc.free(argv);
        calloc.free(envp);
        calloc.free(options);
      }

      if (_handle == nullptr) {
        throw StateError('Failed to create PTY: ${_getPtyError()}');
      }

      _finalizer.attach(this, _handle.cast(), detach: this);
      pid = native.pty_getpid(_handle);
      _output;
      _exitPort.first.then(_onExitCode);
    } catch (_) {
      _stdoutPort.close();
      _exitPort.close();
      rethrow;
    }
  }

  final _stdoutPort = ReceivePort();

  final _exitPort = ReceivePort();

  final _exitCodeCompleter = Completer<int>();

  late final Pointer<native.PtyHandle> _handle;

  /// Given back once the process has exited and its output has ended: until
  /// then the terminal is in use, by what the process left running too.
  var _released = false;

  /// The output stream from the pseudo-terminal. Note that pseudo-terminals
  /// do not distinguish between stdout and stderr.
  ///
  /// Ends once everything the process wrote has been delivered, which may be
  /// after [exitCode] completes: the end is a marker the read thread posts after
  /// the last chunk.
  ///
  /// Paused, it pauses the process: what it writes past the terminal's own
  /// buffer and a little more waits until this is resumed.
  Stream<Uint8List> get output => _output.stream;

  /// What [_stdoutPort] delivers, listened to from the start so the port is
  /// closed at the end of output whether or not anyone reads it.
  late final _output = () {
    late final StreamController<Uint8List> controller;
    // Chunks buffered while the listener is paused: kept unacknowledged until
    // actually dispatched so backpressure stays bounded under `await for`.
    final queue = ListQueue<Uint8List>();
    var eof = false;
    var cancelled = false;
    var pumpScheduled = false;

    void ack() {
      if (!_released) native.pty_ack_read(_handle);
    }

    void closeIfDone() {
      if (eof && queue.isEmpty && !controller.isClosed) {
        controller.close();
      }
    }

    late void Function() pump;
    void schedulePump() {
      if (pumpScheduled) return;
      pumpScheduled = true;
      scheduleMicrotask(() {
        pumpScheduled = false;
        pump();
      });
    }

    pump = () {
      if (cancelled || pumpScheduled) return;
      // Nobody listening is no reason to stop a process: its exit may be all
      // that is waited for.
      if (controller.hasListener && controller.isPaused) return;
      if (queue.isEmpty) {
        closeIfDone();
        return;
      }
      final chunk = queue.removeFirst();
      controller.add(chunk);
      ack();
      // Yield a microtask before dispatching the next chunk so a listener that
      // pauses on delivery (such as `await for`) can pause before another chunk
      // is acknowledged.
      if (queue.isNotEmpty) {
        schedulePump();
      } else {
        closeIfDone();
      }
    };

    void onCancel() {
      cancelled = true;
      while (queue.isNotEmpty) {
        queue.removeFirst();
        ack();
      }
      closeIfDone();
    }

    controller = StreamController<Uint8List>(
      onResume: pump,
      onCancel: onCancel,
    );
    _stdoutPort.listen(
      (message) {
        if (message is Uint8List) {
          if (cancelled) {
            ack();
            return;
          }
          queue.add(message);
          pump();
        } else if (message == null) {
          _stdoutPort.close();
        }
      },
      onDone: () {
        eof = true;
        _outputEnded = true;
        _release();
        closeIfDone();
      },
    );
    return controller;
  }();

  var _outputEnded = false;

  void _release() {
    if (_released || !_outputEnded || !_exitCodeCompleter.isCompleted) return;
    _released = true;
    _finalizer.detach(this);
    native.pty_close(_handle);
  }

  /// A `Future` which completes with the exit code of the process
  /// when the process completes.
  ///
  /// The handling of exit codes is platform specific.
  ///
  /// On Linux and OS X a normal exit code will be a positive value in
  /// the range `[0..255]`. If the process was terminated due to a signal
  /// the exit code will be a negative value in the range `[-255..-1]`,
  /// where the absolute value of the exit code is the signal
  /// number. For example, if a process crashes due to a segmentation
  /// violation the exit code will be -11, as the signal SIGSEGV has the
  /// number 11.
  ///
  /// On Windows a process can report any 32-bit value as an exit
  /// code. When returning the exit code this exit code is turned into
  /// a signed value. Some special values are used to report
  /// termination due to some system event. E.g. if a process crashes
  /// due to an access violation the 32-bit exit code is `0xc0000005`,
  /// which will be returned as the negative number `-1073741819`. To
  /// get the original 32-bit value use `(0x100000000 + exitCode) &
  /// 0xffffffff`.
  ///
  /// There is no guarantee that [output] have finished reporting the buffered
  /// output of the process when the returned future completes.
  /// To be sure that all output is captured, wait for the done event on the
  /// streams.
  Future<int> get exitCode => _exitCodeCompleter.future;

  /// The process id of the process running in the pseudo-terminal.
  late final int pid;

  /// Write data to the pseudo-terminal.
  ///
  /// Nothing once the process has exited and its output has ended.
  void write(Uint8List data) {
    if (_released) return;
    final buf = malloc<Int8>(data.length);
    buf.asTypedList(data.length).setAll(0, data);
    native.pty_write(_handle, buf.cast(), data.length);
    malloc.free(buf);
  }

  /// Resize the pseudo-terminal.
  void resize(int rows, int cols) {
    if (_released) return;
    native.pty_resize(_handle, rows, cols);
  }

  /// Kill the process running in the pseudo-terminal.
  ///
  /// When possible, [signal] will be sent to the process. This includes
  /// Linux and OS X. The default signal is [ProcessSignal.sigterm]
  /// which will normally terminate the process.
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    return Process.killPid(pid, signal);
  }

  void _onExitCode(dynamic exitCode) {
    _exitPort.close();
    _exitCodeCompleter.complete(exitCode);
    _release();
  }
}

/// Builds the environment map passed to a spawned PTY process.
///
/// On Windows, shells such as PowerShell (`pwsh.exe`), Git Bash, WSL, and
/// Nushell rely on the host Windows environment (`SystemRoot`, `USERPROFILE`,
/// `APPDATA`, `LOCALAPPDATA`, `TEMP`, `Path`, `PATHEXT`, `PSModulePath`, etc.),
/// so the full parent environment is preserved with case-insensitive key
/// merging.
@visibleForTesting
Map<String, String> buildPtyEnvironment({
  required Map<String, String> parent,
  Map<String, String>? overrides,
  required bool isWindows,
}) {
  if (isWindows) {
    final result = <String, String>{};
    final lowerToKey = <String, String>{};

    void put(String key, String value) {
      final lower = key.toLowerCase();
      final existing = lowerToKey[lower];
      if (existing != null && existing != key) {
        result.remove(existing);
      }
      lowerToKey[lower] = key;
      result[key] = value;
    }

    for (final entry in parent.entries) {
      put(entry.key, entry.value);
    }
    if (!lowerToKey.containsKey('term')) {
      put('TERM', 'xterm-256color');
    }
    if (!lowerToKey.containsKey('lang')) {
      put('LANG', 'en_US.UTF-8');
    }
    if (overrides != null) {
      for (final entry in overrides.entries) {
        put(entry.key, entry.value);
      }
    }
    // CreateProcessW requires Unicode environment blocks to be sorted
    // case-insensitively by variable name.
    final sortedEntries = result.entries.toList()
      ..sort(
        (a, b) => a.key.toUpperCase().compareTo(b.key.toUpperCase()),
      );
    return Map<String, String>.fromEntries(sortedEntries);
  }

  final effectiveEnv = <String, String>{
    'TERM': 'xterm-256color',
    // Without this, tools like "vi" produce sequences that are not UTF-8 friendly.
    'LANG': 'en_US.UTF-8',
  };

  const envValuesToCopy = {
    'LOGNAME',
    'USER',
    'DISPLAY',
    'LC_TYPE',
    'LC_CTYPE',
    'LANG',
    'HOME',
    'PATH',
  };

  for (final entry in parent.entries) {
    if (envValuesToCopy.contains(entry.key)) {
      effectiveEnv[entry.key] = entry.value;
    }
  }

  if (overrides != null) {
    for (final entry in overrides.entries) {
      effectiveEnv[entry.key] = entry.value;
    }
  }
  return effectiveEnv;
}

Map<String, String> _buildEffectiveEnvironment({
  required Map<String, String> parent,
  Map<String, String>? overrides,
  required bool isWindows,
}) => buildPtyEnvironment(
  parent: parent,
  overrides: overrides,
  isWindows: isWindows,
);

String? _getPtyError() {
  final error = native.pty_error();

  if (error == nullptr) {
    return null;
  }

  return error.cast<Utf8>().toDartString();
}
