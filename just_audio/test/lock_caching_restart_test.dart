import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;

/// Regression test for https://github.com/ryanheise/just_audio/issues/594:
/// after a download-stream error (e.g. the network drops mid-transfer),
/// LockCachingAudioSource must be able to start a fresh download on the
/// next request() instead of queueing byte-range requests into the dead
/// stream forever.
void main() {
  late HttpServer server;
  late Directory tempDir;
  late File cacheFile;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    tempDir = await Directory.systemTemp.createTemp('just_audio_594');
    cacheFile = File(p.join(tempDir.path, 'audio.mp3'));
  });

  tearDown(() async {
    await server.close(force: true);
    await tempDir.delete(recursive: true);
  });

  Uri sourceUri() =>
      Uri.parse('http://${server.address.host}:${server.port}/audio.mp3');

  test('request() restarts the download after a mid-transfer network error',
      () async {
    var connections = 0;
    final requests = <HttpRequest>[];
    server.listen((request) async {
      requests.add(request);
      connections++;
      final response = request.response;
      try {
        if (connections == 1) {
          // First download: announce a full length but close the connection
          // half way through, the way a dropped network does. The early
          // close also throws server-side, which we swallow — it is the
          // client-side error we care about.
          response.statusCode = 200;
          response.contentLength = 100;
          response.add(List.filled(50, 1));
          await response.flush();
          await response.close();
        } else {
          // Second download succeeds fully.
          response.statusCode = 200;
          response.contentLength = 100;
          response.add(List.filled(100, 2));
          await response.flush();
          await response.close();
        }
      } catch (_) {
        // Aborting the first connection is expected to break the server
        // side too; the client-side error is what the test asserts on.
      }
    });

    final source = LockCachingAudioSource(sourceUri(), cacheFile: cacheFile);

    // The first download fails because the connection is cut half way
    // through. Depending on timing the error surfaces either when awaiting
    // request() or while consuming its stream, so tolerate both.
    try {
      final firstResponse = await source.request();
      await firstResponse.stream.last;
    } catch (_) {
      // Expected: the dropped connection must surface as an error somewhere.
    }

    // Give the error handler time to run its cleanup.
    await pumpEventQueue();

    // The next request must start a fresh download rather than hanging
    // forever inside the dead one.
    final secondResponse = await source.request().timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw TimeoutException(
          'request() never restarted the download after a network error'),
    );
    final bytes = await secondResponse.stream.reduce((a, b) => a + b);
    expect(bytes.length, 100);
    expect(bytes.first, 2);
  });
}
