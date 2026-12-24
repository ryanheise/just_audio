// Run on an iOS simulator or device:
//
//   flutter test integration_test/activation_failure_test.dart -d <ios-device>
//
// audio_session only talks to AVAudioSession when Platform.isIOS is true, so
// this cannot run in the host unit tests. A refused activation cannot be
// triggered on demand, so the av_audio_session channel is faked here: while
// [rejectActivation] is true, setActive(true) gets the same error reply that
// audio_session's DarwinAudioSession.m sends when activation fails.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_audio/just_audio.dart';

const _avAudioSessionChannel = MethodChannel('com.ryanheise.av_audio_session');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  var rejectActivation = false;

  Future<void> sendFromNative(String method, List<Object?> args) async {
    final completer = Completer<void>();
    await messenger.handlePlatformMessage(
      _avAudioSessionChannel.name,
      _avAudioSessionChannel.codec.encodeMethodCall(MethodCall(method, args)),
      (_) => completer.complete(),
    );
    await completer.future;
    // Let the interruption listeners run.
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  setUp(() {
    rejectActivation = false;
    messenger.setMockMethodCallHandler(_avAudioSessionChannel, (call) async {
      if (call.method == 'setActive') {
        final active = (call.arguments as List)[0] as bool;
        if (active && rejectActivation) {
          throw PlatformException(
              code: '560557684', message: 'Session activation failed');
        }
        return true;
      }
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_avAudioSessionChannel, null);
  });

  test('play() reverts playing when audio session activation throws', () async {
    final player = AudioPlayer();
    addTearDown(player.dispose);
    rejectActivation = true;

    Object? error;
    try {
      await player.play().timeout(const Duration(seconds: 2));
    } catch (e) {
      error = e;
    }

    expect(player.playing, isFalse,
        reason: 'playing stayed true after activation failed (error: $error)');
    expect(error, isNot(isA<TimeoutException>()),
        reason: 'play() never completed after activation failed');

    // The player must not be stuck: once activation succeeds again, play()
    // must actually request activation instead of returning early.
    rejectActivation = false;
    var activationRequests = 0;
    messenger.setMockMethodCallHandler(_avAudioSessionChannel, (call) async {
      if (call.method == 'setActive') activationRequests++;
      return call.method == 'setActive' ? true : null;
    });
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(activationRequests, 1);
    expect(player.playing, isTrue);
  }, skip: !Platform.isIOS);

  test(
      'resuming after an interruption does not leak an unhandled error '
      'when activation throws', () async {
    final uncaught = <Object>[];
    late AudioPlayer player;
    // The player's interruption listener runs in the zone the player was
    // created in, so its internal play() error lands here if nobody handles it.
    runZonedGuarded(() {
      player = AudioPlayer();
    }, (e, _) => uncaught.add(e));
    addTearDown(() => player.dispose());

    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(player.playing, isTrue);

    // Interruption began (type 0, options 0, wasSuspended false).
    await sendFromNative('onInterruptionEvent', [0, 0, false]);
    expect(player.playing, isFalse);

    rejectActivation = true;
    // Interruption ended (type 1) with shouldResume (options 1).
    await sendFromNative('onInterruptionEvent', [1, 1, false]);

    expect(uncaught, isEmpty,
        reason: 'internal play() on interruption end leaked an error');
    expect(player.playing, isFalse,
        reason: 'playing is true but the audio session was not activated');
  }, skip: !Platform.isIOS);
}
