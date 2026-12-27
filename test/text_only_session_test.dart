import 'dart:async';

import 'package:elevenlabs_agents/elevenlabs_agents.dart';
import 'package:elevenlabs_agents/src/connection/livekit_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' as livekit;

/// Records [setMicrophoneEnabled] without opening a capture device.
class _Microphone extends Fake implements livekit.LocalParticipant {
  int publications = 0;
  bool? enabled;
  livekit.AudioCaptureOptions? options;

  @override
  Future<livekit.LocalTrackPublication<livekit.LocalTrack>?>
      setMicrophoneEnabled(
    bool enabled, {
    livekit.AudioCaptureOptions? audioCaptureOptions,
  }) async {
    publications++;
    this.enabled = enabled;
    options = audioCaptureOptions;
    return null;
  }
}

class _VoiceRoom extends livekit.Room {
  _VoiceRoom(this.microphone);

  final _Microphone microphone;

  @override
  livekit.LocalParticipant? get localParticipant => microphone;
}

/// Connects without a server and uses [_microphone] as the local participant,
/// so the real [LiveKitManager.publishMicrophone] runs.
class _Harness extends LiveKitManager {
  _Harness(this.microphone);

  final _Microphone microphone;
  int roomConnects = 0;

  @override
  void listenToRoom(livekit.Room room) {
    unawaited(room.dispose());
    super.listenToRoom(_VoiceRoom(microphone));
  }

  @override
  Future<void> connectRoom(
    livekit.Room room,
    String serverUrl,
    String token,
  ) async {
    roomConnects++;
  }
}

/// LiveKit stand-in for [ConversationClient] session-start tests.
class _ClientLiveKit extends LiveKitManager {
  final textOnlyFlags = <bool>[];
  final sent = <Map<String, dynamic>>[];
  final _ready = StreamController<void>.broadcast();
  final _data = StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<void> get roomReadyStream => _ready.stream;

  @override
  Stream<Map<String, dynamic>> get dataStream => _data.stream;

  @override
  Future<void> connect(
    String serverUrl,
    String token, {
    bool textOnly = false,
  }) async {
    textOnlyFlags.add(textOnly);
    _ready.add(null);
  }

  @override
  Future<void> sendMessage(Map<String, dynamic> message) async {
    sent.add(message);
  }

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> dispose() async {
    await _ready.close();
    await _data.close();
  }
}

Map<String, dynamic>? _conversationOverride(Map<String, dynamic> message) {
  final config =
      message['conversation_config_override'] as Map<String, dynamic>;
  return config['conversation'] as Map<String, dynamic>?;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LiveKitManager microphone publish', () {
    late _Microphone microphone;
    late _Harness manager;

    setUp(() {
      microphone = _Microphone();
      manager = _Harness(microphone);
    });

    tearDown(() => manager.dispose());

    test('a voice session publishes the microphone once', () async {
      await manager.connect('wss://livekit.rtc.elevenlabs.io', 'token');

      expect(manager.roomConnects, 1);
      expect(microphone.publications, 1);
      expect(microphone.enabled, isTrue);
      expect(microphone.options, same(LiveKitManager.voiceCaptureOptions));
    });

    test('an omitted textOnly flag still publishes the microphone', () async {
      await manager.connect(
        'wss://livekit.rtc.elevenlabs.io',
        'token',
        textOnly: false,
      );

      expect(microphone.publications, 1);
      expect(microphone.enabled, isTrue);
    });

    test('a text-only session connects without a microphone track', () async {
      final ready = manager.roomReadyStream.first;

      await manager.connect(
        'wss://livekit.rtc.elevenlabs.io',
        'token',
        textOnly: true,
      );
      await ready;

      expect(manager.roomConnects, 1);
      expect(microphone.publications, 0);
    });
  });

  group('ConversationClient textOnly', () {
    late _ClientLiveKit liveKit;
    late ConversationClient client;

    setUp(() {
      liveKit = _ClientLiveKit();
      client = ConversationClient.withLiveKitManager(liveKitManager: liveKit);
    });

    tearDown(() => client.dispose());

    test('the default session asks LiveKit to publish audio', () async {
      await client.startSession(conversationToken: 'token');

      expect(client.status, ConversationStatus.connected);
      expect(liveKit.textOnlyFlags, [false]);
      expect(_conversationOverride(liveKit.sent.single), isNull);
    });

    test('a conversation textOnly override does not skip the microphone',
        () async {
      await client.startSession(
        conversationToken: 'token',
        overrides: ConversationOverrides(
          conversation: ConversationSettingsOverrides(textOnly: true),
        ),
      );

      expect(liveKit.textOnlyFlags, [false]);
      expect(_conversationOverride(liveKit.sent.single), {'text_only': true});
    });

    test('textOnly skips the microphone and tells the agent', () async {
      await client.startSession(
        conversationToken: 'token',
        userId: 'user-1',
        textOnly: true,
        dynamicVariables: {'user_name': 'Ada'},
        overrides: ConversationOverrides(
          agent: AgentOverrides(firstMessage: 'Hello'),
          conversation: ConversationSettingsOverrides(
            maxDurationSeconds: 30,
            textOnly: false,
          ),
        ),
      );

      expect(client.status, ConversationStatus.connected);
      expect(liveKit.textOnlyFlags, [true]);

      final message = liveKit.sent.single;
      expect(message['type'], 'conversation_initiation_client_data');
      expect(message['user_id'], 'user-1');
      expect(message['dynamic_variables'], {'user_name': 'Ada'});
      expect(
        (message['conversation_config_override']
            as Map<String, dynamic>)['agent'],
        {'first_message': 'Hello'},
      );
      expect(_conversationOverride(message), {
        'max_duration_seconds': 30,
        'text_only': true,
      });
    });
  });
}
