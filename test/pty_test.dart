import 'dart:async';
import 'dart:convert';
import 'dart:io';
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
        r'stty -opost; i=0; while [ $i -lt 400 ]; do printf %01024d $i; i=$((i+1)); echo $i > "$0"; done',
        progress.path,
      ],
    );
    var received = 0;
    final done = Completer<void>();
    final listening = pty.output.listen((chunk) => received += chunk.length, onDone: done.complete);
    while (received == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    listening.pause();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final reached = int.parse(progress.readAsStringSync());
    expect(reached, lessThan(400));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(int.parse(progress.readAsStringSync()), reached);

    listening.resume();
    await done.future;
    expect(received, 400 * 1024);
    expect(await pty.exitCode, 0);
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
