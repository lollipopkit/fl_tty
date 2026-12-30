import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:fl_tty/fl_tty.dart';
import 'package:flutter_test/flutter_test.dart';

/// Loads the library `hook/build.dart` builds, which is the point: a pty that
/// starts is a library that was built, bundled and found.
void main() {
  test('a pty runs a command and hands back what it printed', () async {
    final pty = Pty.start('/bin/sh', arguments: ['-c', 'printf hello']);
    final out = await pty.output.cast<List<int>>().transform(utf8.decoder).join();
    expect(out, contains('hello'));
    expect(await pty.exitCode, 0);
  }, skip: Platform.isWindows);

  test('a local session says how its program ended', () async {
    final backend = LocalShellBackend();
    addTearDown(backend.close);
    Future<int?> run(String command, {bool close = false}) async {
      final session = await backend.execute(command, width: 80, height: 24) as ExitStatusShell;
      session.stdout?.listen((_) {});
      expect(session.exitCode, isNull);
      if (close) session.close();
      await session.done;
      return session.exitCode;
    }

    expect(await run('exit 3'), 3);
    expect(await run('true'), 0);
    // Hung up on.
    expect(await run('exec sleep 60', close: true), isNegative);
  }, skip: Platform.isWindows);

  test('an ended one leaves no descriptor and no thread', () async {
    int entries(String of) => Directory('/proc/self/$of').listSync().length;
    Future<void> once() async {
      final pty = Pty.start('/bin/sh', arguments: ['-c', 'printf hello']);
      expect(await pty.output.length, isPositive);
      await pty.exitCode;
      pty
        ..write(Uint8List.fromList([10]))
        ..resize(30, 90);
    }

    await once();
    final (fds, threads) = (entries('fd'), entries('task'));
    for (var i = 0; i < 20; i++) {
      await once();
    }
    // The threads end on their own once the terminal is let go.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(entries('fd'), lessThan(fds + 5));
    expect(entries('task'), lessThan(threads + 5));
  }, skip: !Platform.isLinux);

  test('a paused listener pauses the program, and loses nothing', () async {
    final dir = await Directory.systemTemp.createTemp('fl-tty-pty-');
    addTearDown(() => dir.delete(recursive: true));
    // Says how far it got beside the terminal it writes to.
    final progress = File('${dir.path}/at');
    final pty = Pty.start(
      '/bin/sh',
      arguments: [
        '-c',
        r'stty -opost; i=0; while [ $i -lt 4000 ]; do printf %01024d $i; i=$((i+1)); echo $i > "$0.tmp" && mv "$0.tmp" "$0"; done',
        progress.path,
      ],
    );
    var received = 0;
    final done = Completer<void>();
    late final StreamSubscription<Uint8List> listening;
    listening = pty.output.listen((chunk) {
      // At the first of it: far from the end, however fast it is written.
      if (received == 0) listening.pause();
      received += chunk.length;
    }, onDone: done.complete);

    final reached = await _waitForStableProgress(progress);
    expect(reached, lessThan(4000));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(_readProgress(progress), reached);

    listening.resume();
    await done.future;
    expect(received, 4000 * 1024);
    expect(await pty.exitCode, 0);
  }, skip: Platform.isWindows);

  test('slow await-for consumer keeps producer bounded within window', () async {
    final dir = await Directory.systemTemp.createTemp('fl-tty-pty-');
    addTearDown(() => dir.delete(recursive: true));
    final progress = File('${dir.path}/at');
    // 500 iterations * 16 KiB = 8 MiB total, well above the 32 * 4 KiB window.
    final pty = Pty.start(
      '/bin/sh',
      arguments: [
        '-c',
        r'stty -opost; blk=$(printf %016384d 0); i=0; while [ $i -lt 500 ]; do printf %s "$blk"; i=$((i+1)); echo $i > "$0.tmp" && mv "$0.tmp" "$0"; done',
        progress.path,
      ],
    );

    var chunks = 0;
    var received = 0;
    int? reachedAfterSlowChunks;
    await for (final chunk in pty.output) {
      received += chunk.length;
      chunks++;
      if (chunks <= 40) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
        if (chunks == 40) {
          reachedAfterSlowChunks = _readProgress(progress);
        }
      }
    }

    // With 40 chunks (<= 160 KiB) consumed plus 32-chunk window (128 KiB) and
    // kernel PTY buffer, the producer must stay far below the 500-block total.
    expect(reachedAfterSlowChunks, isNotNull);
    expect(reachedAfterSlowChunks!, lessThan(100));
    expect(received, 500 * 16384);
    expect(await pty.exitCode, 0);
  }, skip: Platform.isWindows);

  test('a program goes on when the isolate that read it is gone', () async {
    final dir = await Directory.systemTemp.createTemp('fl-tty-pty-');
    addTearDown(() => dir.delete(recursive: true));
    final ended = File('${dir.path}/ended');
    final isolate = await Isolate.spawn(_startAndPause, ended.path);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(ended.existsSync(), isFalse);

    isolate.kill(priority: Isolate.immediate);
    for (var i = 0; i < 100 && !ended.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(ended.existsSync(), isTrue);
  }, skip: Platform.isWindows);

  test('writing to a program that does not read holds nothing up', () async {
    final pty = Pty.start('/bin/sh', arguments: ['-c', 'stty raw -echo; echo ready; sleep 2; head -c 200000 | wc -c']);
    final said = StringBuffer();
    final ready = Completer<void>();
    final done = Completer<void>();
    pty.output.cast<List<int>>().transform(utf8.decoder).listen((text) {
      said.write(text);
      if (said.toString().contains('ready') && !ready.isCompleted) ready.complete();
    }, onDone: done.complete);
    await ready.future;

    final watch = Stopwatch()..start();
    for (var i = 0; i < 4; i++) {
      pty.write(Uint8List(50000)..fillRange(0, 50000, 0x61 + i));
    }
    expect(watch.elapsedMilliseconds, lessThan(500));
    await done.future;
    expect(said.toString(), contains('200000'));
  }, skip: Platform.isWindows);
}

/// Writes more than a terminal holds, then [ended], to a listener that never
/// asks for more.
void _startAndPause(String ended) {
  Pty.start(
    '/bin/sh',
    arguments: ['-c', r'head -c 2000000 /dev/zero | tr "\0" x; : > "$0"', ended],
  ).output.listen((_) {}).pause();
}

int? _readProgress(File progress) {
  if (!progress.existsSync()) return null;
  final text = progress.readAsStringSync().trim();
  if (text.isEmpty) return null;
  return int.tryParse(text);
}

Future<int> _waitForStableProgress(File progress) async {
  int? last;
  var stable = 0;
  for (var i = 0; i < 60; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final current = _readProgress(progress);
    if (current == null) continue;
    if (current == last) {
      stable++;
      if (stable >= 4) return current;
    } else {
      last = current;
      stable = 0;
    }
  }
  return last ?? (throw StateError('Progress file was never written'));
}
