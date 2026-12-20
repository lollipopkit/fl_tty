import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fl_tty/fl_tty.dart';
import 'package:flutter/services.dart';

import 'helpers/local_http.dart';

/// Which of the manifests on hand gets believed.
///
/// The interesting cases are all failures, and they are all silent: a refused
/// fetch, a dropped cache and a successful one that happened to be older than
/// what shipped look identical from the outside — the app carries on either
/// way. What separates them is which manifest is in force afterwards, so that
/// is what these assert.
///
/// The signed fixture is real, from the key that signs `shellbox-rootfs`. Its
/// serial is 1, never newer than the bundled asset, so it verifies cleanly and
/// must not displace the bundled copy.
void main() {
  late Uint8List signed;
  late Uint8List signature;
  late String bundledJson;
  late int bundledSerial;

  setUpAll(() {
    // loadLocal reads the bundled asset through rootBundle, which needs one.
    TestWidgetsFlutterBinding.ensureInitialized();
    signed = File(
      'test/fixtures/rootfs_manifest/signed.json',
    ).readAsBytesSync();
    signature = File(
      'test/fixtures/rootfs_manifest/signed.json.sig',
    ).readAsBytesSync();
    bundledJson = File('assets/rootfs_manifest.json').readAsStringSync();
    bundledSerial = RootfsManifest.parse(bundledJson).serial;
  });

  late MemoryTtySettings settings;

  setUp(() async {
    FlTty.settings = settings = MemoryTtySettings();
    // A package's own tests bundle its assets without the `packages/fl_tty/`
    // prefix an app sees them under.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler('flutter/assets', (msg) async {
      final key = utf8.decode(msg!.buffer.asUint8List(msg.offsetInBytes, msg.lengthInBytes));
      if (key != LinuxDistros.bundledAsset) return null;
      return ByteData.sublistView(utf8.encode(bundledJson));
    });
    // What `Rootfs.prepare` would have adopted before any of this runs.
    LinuxDistros.adopt(RootfsManifest.parse(bundledJson));
  });


  /// A Dio that answers the manifest URL with [body] and the signature URL
  /// with [sig], or fails with [error] for everything.
  Dio fakeDio({List<int>? body, List<int>? sig, Object? error}) {
    final dio = Dio();
    dio.httpClientAdapter = _Adapter(body: body, sig: sig, error: error);
    return dio;
  }

  Future<bool> refresh({required Dio dio}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      try {
        final response = await dio.httpClientAdapter.fetch(
          RequestOptions(path: request.uri.path),
          null,
          null,
        );
        request.response.statusCode = response.statusCode;
        await request.response.addStream(response.stream);
      } catch (_) {
        request.response.statusCode = 503;
      }
      await request.response.close();
    });
    final http = LocalHttp(server);
    try {
      return await HttpOverrides.runWithHttpOverrides(
        RootfsManifestSource.refresh,
        http,
      );
    } finally {
      expect(http.closed, http.created);
      if (http.created > 0) {
        expect(
          http.connectionTimeouts,
          everyElement(const Duration(seconds: 20)),
        );
      }
      dio.close();
      await server.close(force: true);
    }
  }

  group('refresh', () {
    test(
      'a body far larger than a manifest is refused while it arrives',
      () async {
        // Over a real socket, because a fake adapter cannot express the thing
        // under test: its stream ignores backpressure, so the producer runs to
        // completion whatever the consumer does, and a chunk count measures the
        // fake rather than the code.
        //
        // A refusal on its own proves nothing either — megabytes of zeros fail
        // the signature check just as well, so a test that looked only at the
        // result passed happily while the whole body was read into memory
        // first. What separates the two is *when*: this server sends more than
        // the cap and then stalls, so a reader that stops at the cap answers at
        // once and one that waits for the end waits for the receive timeout.
        // `ensureInitialized` above installs Flutter's HttpOverrides, which
        // answers every request 400 without a socket being opened. A real one
        // is the whole point here, so this test asks for the real client back.
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        unawaited(() async {
          await for (final request in server) {
            try {
              for (var i = 0; i < 6; i++) {
                request.response.add(Uint8List(64 * 1024));
                await request.response.flush();
              }
              // And then nothing, for as long as anyone is listening.
              await Completer<void>().future;
            } catch (_) {
              // The client hung up, which is the point.
            }
          }
        }());

        final watch = Stopwatch()..start();
        await HttpOverrides.runWithHttpOverrides(() async {
          await expectLater(
            RootfsManifestSource.get(
              Dio(),
              'http://${server.address.address}:${server.port}/manifest.json',
            ),
            throwsStateError,
          );
        }, _RealHttp());
        watch.stop();

        // The receive timeout is 20s. Anything near it means the read ran on
        // waiting for the end of a body that never ends.
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 5)),
          reason: 'refused while the body was still arriving',
        );
      },
    );

    test(
      'the cap is a limit on what is kept, not on what is kept plus one chunk',
      () async {
        // The boundary either side of it. Exactly the cap is a manifest — a
        // large one, but the number is the promise — and one byte more is not.
        //
        // This pins the arithmetic, not the ordering: whether the check runs
        // before or after the chunk is added is not visible from out here, and
        // over a socket a chunk is whatever the read buffer gave, so the two
        // orderings differ by at most one buffer. The reason to check first is
        // that "at most one buffer" is the server's number to choose and not
        // ours.
        const cap = 256 * 1024;

        expect(
          await RootfsManifestSource.get(
            fakeDio(body: Uint8List(cap)),
            'https://x.test/manifest.json',
          ),
          hasLength(cap),
        );
        await expectLater(
          RootfsManifestSource.get(
            fakeDio(body: Uint8List(cap + 1)),
            'https://x.test/manifest.json',
          ),
          throwsStateError,
        );
      },
    );

    test('two overlapping refreshes are one fetch', () async {
      // Two racing to commit, and the one finishing last wins — which need not
      // be the one that started last. A slower fetch of an older manifest
      // would be adopted over a newer one, and would write its lower serial
      // over the high-water mark the replay guard is. Entering the Linux
      // settings page twice in quick succession is all it takes.
      final dio = _Counting(fakeDio(body: signed, sig: signature));

      final results = await Future.wait([refresh(dio: dio), refresh(dio: dio)]);

      expect(results, [false, false]);
      // Two requests — the manifest and its signature — not four.
      expect(dio.requests, 2);
      expect(settings.manifestSerial, 1);
    });

    test('and a later one still fetches', () async {
      // Joined while it is running, not memoised. A page entered again
      // tomorrow has to be able to see a newer manifest.
      final dio = _Counting(fakeDio(body: signed, sig: signature));

      await refresh(dio: dio);
      await refresh(dio: dio);

      expect(dio.requests, 4);
    });

    test('a fetch that cannot happen leaves what was in force', () async {
      final before = LinuxDistros.current.serial;
      final changed = await refresh(dio: fakeDio(error: 'no network'));
      expect(changed, isFalse);
      expect(LinuxDistros.current.serial, before);
      // Nothing was cached, so a later launch does not read a half-fetch.
      expect(settings.manifestCache, isEmpty);
    });

    test('a tampered manifest is refused and not cached', () async {
      final tampered = Uint8List.fromList(signed);
      tampered[tampered.length ~/ 2] ^= 0x01;

      final changed = await refresh(
        dio: fakeDio(body: tampered, sig: signature),
      );
      expect(changed, isFalse);
      expect(settings.manifestCache, isEmpty);
      // And it must not count as accepted, or a later genuine manifest with a
      // lower serial would be refused on its account.
      expect(settings.manifestSerial, 0);
    });

    test('a verified manifest is cached and its serial recorded', () async {
      final changed = await refresh(
        dio: fakeDio(body: signed, sig: signature),
      );
      // Older than the bundled copy (serial 1 < 5), so nothing is displaced...
      expect(changed, isFalse);
      // ...but it verified, so it is kept and counted.
      expect(base64Decode(settings.manifestCache), signed);
      expect(settings.manifestSerial, 1);
    });

    test('a replay below the accepted serial is refused', () async {
      // The device has already seen something newer.
      settings.manifestSerial = 99;

      final changed = await refresh(
        dio: fakeDio(body: signed, sig: signature),
      );
      expect(changed, isFalse);
      expect(settings.manifestCache, isEmpty);
      // The high-water mark does not move down.
      expect(settings.manifestSerial, 99);
    });

    test('something far too large is not read as a manifest', () async {
      final changed = await refresh(
        dio: fakeDio(body: List.filled(512 * 1024, 0x20), sig: signature),
      );
      expect(changed, isFalse);
    });
  });

  group('loadLocal', () {
    test('with no cache, the bundled copy is what is in force', () async {
      await RootfsManifestSource.loadLocal();
      expect(LinuxDistros.current.serial, bundledSerial);
      expect(LinuxDistros.installable, isNotEmpty);
    });

    test('a cache that no longer verifies is dropped, not used', () async {
      final tampered = Uint8List.fromList(signed);
      tampered[10] ^= 0x01;
      settings.manifestCache = base64Encode(tampered);
      settings.manifestCacheSig = base64Encode(signature);

      await RootfsManifestSource.loadLocal();

      // Fell back rather than carried on with it, and cleared it so the next
      // launch does not repeat the work.
      expect(LinuxDistros.current.serial, bundledSerial);
      expect(settings.manifestCache, isEmpty);
    });

    test(
      'a cache no newer than the bundled copy does not displace it',
      () async {
        // What happens after an app update ships a manifest at least as new as
        // the last fetched one: the bundled copy stays. Believing the cache
        // here would move a device backwards.
        settings.manifestCache = base64Encode(signed);
        settings.manifestCacheSig = base64Encode(signature);

        await RootfsManifestSource.loadLocal();

        expect(LinuxDistros.current.serial, bundledSerial);
        // Still there: it verified, so there is no reason to throw it away.
        expect(settings.manifestCache, isNotEmpty);
      },
    );

    test(
      'a cache with the same serial as the bundled copy does not displace it',
      () async {
        final signedMap =
            json.decode(utf8.decode(signed)) as Map<String, dynamic>;
        final signedAlpine =
            ((signedMap['distros'] as Map<String, dynamic>)['alpine']
                    as Map<String, dynamic>)['releases']
                as List;
        final cachedAlpineVersion =
            (signedAlpine.first as Map<String, dynamic>)['version'] as String;
        final equalBundled = json.decode(bundledJson) as Map<String, dynamic>;
        equalBundled['serial'] = signedMap['serial'];
        final equalAlpine =
            ((equalBundled['distros'] as Map<String, dynamic>)['alpine']
                    as Map<String, dynamic>)['releases']
                as List;
        (equalAlpine.first as Map<String, dynamic>)['version'] = '9.99.9';
        final equalBundledJson = json.encode(equalBundled);
        rootBundle.evict(LinuxDistros.bundledAsset);
        addTearDown(() => rootBundle.evict(LinuxDistros.bundledAsset));
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler('flutter/assets', (msg) async {
          final key = utf8.decode(
            msg!.buffer.asUint8List(msg.offsetInBytes, msg.lengthInBytes),
          );
          if (key != LinuxDistros.bundledAsset) return null;
          return ByteData.sublistView(utf8.encode(equalBundledJson));
        });
        LinuxDistros.adopt(RootfsManifest.parse(equalBundledJson));
        settings.manifestCache = base64Encode(signed);
        settings.manifestCacheSig = base64Encode(signature);

        await RootfsManifestSource.loadLocal();

        expect(LinuxDistros.current.serial, signedMap['serial']);
        expect(LinuxDistro.alpine.version, '9.99.9');
        expect(LinuxDistro.alpine.version, isNot(cachedAlpineVersion));
        expect(settings.manifestCache, isNotEmpty);
      },
    );

    test('it does not throw when the cache is nonsense', () async {
      // It runs on the startup path. A device with a corrupt cache still has
      // to reach a working app.
      settings.manifestCache = 'not base64 !!';
      settings.manifestCacheSig = 'nor this';

      await RootfsManifestSource.loadLocal();
      expect(LinuxDistros.current.serial, bundledSerial);
    });
  });
}

/// Answers the two URLs the source asks for, and nothing else.
/// A Dio that counts what it was asked for, wrapping [inner]'s adapter.
class _Counting with DioMixin implements Dio {
  _Counting(Dio inner) {
    options = inner.options;
    httpClientAdapter = _Counter(inner.httpClientAdapter, this);
  }

  int requests = 0;
}

class _Counter implements HttpClientAdapter {
  _Counter(this.inner, this.owner);

  final HttpClientAdapter inner;
  final _Counting owner;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    owner.requests++;
    return inner.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) => inner.close(force: force);
}

/// The default `HttpOverrides`, which is to say none at all: its inherited
/// `createHttpClient` builds a real client. Overriding the method to call
/// `HttpClient()` instead would re-enter whichever override is in force and
/// recurse until the stack ran out — which is what it did.
class _RealHttp extends HttpOverrides {}

class _Adapter implements HttpClientAdapter {
  _Adapter({this.body, this.sig, this.error});

  final List<int>? body;
  final List<int>? sig;
  final Object? error;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (error != null) {
      throw DioException(requestOptions: options, error: error);
    }
    final isSig = options.uri.path.endsWith('.sig');
    final payload = isSig ? sig : body;
    if (payload == null) {
      throw DioException(requestOptions: options, error: 'nothing to answer');
    }
    return ResponseBody.fromBytes(payload, 200);
  }

  @override
  void close({bool force = false}) {}
}
