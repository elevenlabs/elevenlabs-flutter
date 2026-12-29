import 'dart:async';
import 'dart:convert';

import 'package:elevenlabs_agents/elevenlabs_agents.dart';
import 'package:elevenlabs_agents/src/connection/livekit_manager.dart';
import 'package:elevenlabs_agents/src/connection/text_conversation.dart';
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

class _FakeSocket implements TextSocket {
  final incoming = StreamController<dynamic>();
  final sent = <String>[];
  @override
  int? closeCode;
  bool closed = false;
  var readyCompleter = Completer<void>();

  @override
  Future<void> get ready => readyCompleter.future;

  @override
  Stream<dynamic> get messages => incoming.stream;

  @override
  void send(String text) => sent.add(text);

  @override
  Future<void> close() async {
    closed = true;
    closeCode ??= 1000;
    if (!incoming.isClosed) {
      await incoming.close();
    }
  }

  Future<void> serverClose(int code) async {
    closeCode = code;
    if (!incoming.isClosed) {
      await incoming.close();
    }
  }
}

class _FakeSockets implements TextSocketFactory {
  final uris = <Uri>[];
  final protocols = <List<String>>[];
  final sockets = <_FakeSocket>[];
  bool failReady = false;

  @override
  Future<TextSocket> open(Uri uri, {required List<String> protocols}) async {
    uris.add(uri);
    this.protocols.add(protocols);
    final socket = _FakeSocket();
    sockets.add(socket);
    if (failReady) {
      // Complete after connect() is awaiting ready. Completing in this turn
      // reports the error as unhandled before that await attaches.
      unawaited(
        Future<void>.delayed(Duration.zero, () {
          if (!socket.readyCompleter.isCompleted) {
            socket.readyCompleter.completeError(StateError('socket failed'));
          }
        }),
      );
    } else if (!socket.readyCompleter.isCompleted) {
      socket.readyCompleter.complete();
    }
    return socket;
  }
}

class _ClientLiveKit extends LiveKitManager {
  final connects = <String>[];
  final sent = <Map<String, dynamic>>[];
  int muteCalls = 0;
  final _ready = StreamController<void>.broadcast();
  final _data = StreamController<Map<String, dynamic>>.broadcast();
  final _disconnects = StreamController<String>.broadcast();
  final _speaking = StreamController<bool>.broadcast();

  @override
  Stream<void> get roomReadyStream => _ready.stream;

  @override
  Stream<Map<String, dynamic>> get dataStream => _data.stream;

  @override
  Stream<String> get disconnectStream => _disconnects.stream;

  @override
  Stream<bool> get speakingStateStream => _speaking.stream;

  @override
  Future<void> connect(String serverUrl, String token) async {
    connects.add(serverUrl);
    _ready.add(null);
  }

  @override
  Future<void> sendMessage(Map<String, dynamic> message) async {
    sent.add(message);
  }

  @override
  Future<void> setMicMuted(bool muted) async {
    muteCalls++;
  }

  @override
  Future<void> disconnect() async {}

  var _disposed = false;

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _ready.close();
    await _data.close();
    await _disconnects.close();
    await _speaking.close();
  }
}

Map<String, dynamic>? _conversationOverride(Map<String, dynamic> message) {
  final config =
      message['conversation_config_override'] as Map<String, dynamic>;
  return config['conversation'] as Map<String, dynamic>?;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('text conversation URI', () {
    test('public agent uses the API origin and SDK source', () {
      final uri = publicTextConversationUri(
        apiEndpoint: 'https://api.elevenlabs.io/',
        agentId: 'agent-1',
      );

      expect(uri.scheme, 'wss');
      expect(uri.host, 'api.elevenlabs.io');
      expect(uri.path, '/v1/convai/conversation');
      expect(uri.queryParameters, {
        'agent_id': 'agent-1',
        'source': 'flutter_sdk',
        'version': packageVersion,
      });
    });

    test('environment and a regional API origin are on the socket URL', () {
      final uri = publicTextConversationUri(
        apiEndpoint: 'http://api.eu.elevenlabs.io',
        agentId: 'agent-1',
        environment: 'staging',
      );

      expect(uri.scheme, 'ws');
      expect(uri.host, 'api.eu.elevenlabs.io');
      expect(uri.queryParameters['environment'], 'staging');
      expect(uri.queryParameters['agent_id'], 'agent-1');
    });

    test('a signed URL keeps its query and gains the SDK source', () {
      final uri = signedTextConversationUri(
        signedUrl:
            'wss://api.elevenlabs.io/v1/convai/conversation?agent_id=a&token=abc',
        environment: 'staging',
      );

      expect(uri.queryParameters, {
        'agent_id': 'a',
        'token': 'abc',
        'source': 'flutter_sdk',
        'version': packageVersion,
        'environment': 'staging',
      });
    });
  });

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
  });

  group('ConversationClient textOnly', () {
    late _ClientLiveKit liveKit;
    late _FakeSockets sockets;
    late ConversationClient client;
    late List<String> errors;

    setUp(() {
      liveKit = _ClientLiveKit();
      sockets = _FakeSockets();
      errors = [];
      client = ConversationClient.withLiveKitManager(
        apiEndpoint: 'https://api.elevenlabs.io',
        liveKitManager: liveKit,
        textSockets: sockets,
        callbacks: ConversationCallbacks(
          onError: (message, [context]) => errors.add(message),
        ),
      );
    });

    tearDown(() => client.dispose());

    ConversationClient openClient({
      String? apiEndpoint,
      ConversationCallbacks? callbacks,
    }) {
      client.dispose();
      liveKit = _ClientLiveKit();
      sockets = _FakeSockets();
      client = ConversationClient.withLiveKitManager(
        apiEndpoint: apiEndpoint,
        liveKitManager: liveKit,
        textSockets: sockets,
        callbacks: callbacks,
      );
      return client;
    }

    test('the default session publishes audio on LiveKit', () async {
      await client.startSession(conversationToken: 'token');

      expect(client.status, ConversationStatus.connected);
      expect(liveKit.connects, ['wss://livekit.rtc.elevenlabs.io']);
      expect(sockets.uris, isEmpty);
      expect(_conversationOverride(liveKit.sent.single), isNull);
    });

    test('a conversation textOnly override does not open the text socket',
        () async {
      await client.startSession(
        conversationToken: 'token',
        overrides: ConversationOverrides(
          conversation: ConversationSettingsOverrides(textOnly: true),
        ),
      );

      expect(liveKit.connects, isNotEmpty);
      expect(sockets.uris, isEmpty);
      expect(_conversationOverride(liveKit.sent.single), {'text_only': true});
    });

    test('textOnly opens the text socket and does not connect LiveKit',
        () async {
      final messages = <String>[];
      openClient(
        apiEndpoint: 'https://api.eu.elevenlabs.io',
        callbacks: ConversationCallbacks(
          onMessage: ({required message, required source}) {
            messages.add(message);
          },
        ),
      );

      await client.startSession(
        agentId: 'agent-1',
        userId: 'user-1',
        environment: 'staging',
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
      expect(liveKit.connects, isEmpty);
      expect(client.isMuted, isTrue);
      expect(sockets.protocols.single, ['convai']);
      expect(sockets.uris.single.scheme, 'wss');
      expect(sockets.uris.single.host, 'api.eu.elevenlabs.io');
      expect(sockets.uris.single.path, '/v1/convai/conversation');
      expect(sockets.uris.single.queryParameters, {
        'agent_id': 'agent-1',
        'source': 'flutter_sdk',
        'version': packageVersion,
        'environment': 'staging',
      });

      final message = jsonDecode(sockets.sockets.single.sent.single)
          as Map<String, dynamic>;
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

      sockets.sockets.single.incoming.add(
        jsonEncode({
          'type': 'agent_response',
          'agent_response_event': {
            'agent_response': 'Hi Ada',
            'event_id': 3,
          },
        }),
      );
      await Future<void>.delayed(Duration.zero);

      expect(messages, ['Hi Ada']);
      expect(liveKit.sent, isEmpty);
    });

    test('a signed URL is the private text-only socket', () async {
      await client.startSession(
        signedUrl:
            'wss://api.elevenlabs.io/v1/convai/conversation?agent_id=priv&token=t',
        textOnly: true,
      );

      expect(liveKit.connects, isEmpty);
      expect(sockets.uris.single.queryParameters['token'], 't');
      expect(sockets.uris.single.queryParameters['agent_id'], 'priv');
      expect(sockets.uris.single.queryParameters['source'], 'flutter_sdk');
    });

    test('textOnly without an agent or signed URL does not connect', () async {
      await expectLater(
        client.startSession(conversationToken: 'livekit-token', textOnly: true),
        throwsArgumentError,
      );

      expect(liveKit.connects, isEmpty);
      expect(sockets.uris, isEmpty);
      expect(client.status, ConversationStatus.disconnected);
    });

    test('signedUrl without textOnly is rejected', () async {
      await expectLater(
        client.startSession(
            signedUrl: 'wss://api.elevenlabs.io/v1/convai/conversation'),
        throwsArgumentError,
      );

      expect(sockets.uris, isEmpty);
    });

    test('mute during a text session does not publish the microphone',
        () async {
      await client.startSession(agentId: 'agent-1', textOnly: true);

      await client.setMicMuted(false);
      await client.toggleMute();

      expect(liveKit.muteCalls, 0);
      expect(errors, [
        'Microphone is unavailable during a text-only session',
        'Microphone is unavailable during a text-only session',
      ]);
    });

    test('a normal server close ends the text session as the agent', () async {
      final reasons = <String>[];
      openClient(
        callbacks: ConversationCallbacks(
          onDisconnect: (details) => reasons.add(details.reason),
        ),
      );
      await client.startSession(agentId: 'agent-1', textOnly: true);

      await sockets.sockets.single.serverClose(1000);
      await Future<void>.delayed(Duration.zero);

      expect(reasons, ['agent']);
      expect(client.status, ConversationStatus.disconnected);
    });

    test('ending a text session does not also report an agent disconnect',
        () async {
      final reasons = <String>[];
      openClient(
        callbacks: ConversationCallbacks(
          onDisconnect: (details) => reasons.add(details.reason),
        ),
      );
      await client.startSession(agentId: 'agent-1', textOnly: true);

      await client.endSession();

      expect(reasons, ['user']);
      expect(sockets.sockets.single.closed, isTrue);
      expect(client.status, ConversationStatus.disconnected);
    });

    test('a failed socket leaves the client disconnected', () async {
      sockets.failReady = true;

      await expectLater(
        client.startSession(agentId: 'agent-1', textOnly: true),
        throwsStateError,
      );

      expect(client.status, ConversationStatus.disconnected);
      expect(errors.single, 'Failed to start session');
      expect(liveKit.connects, isEmpty);
    });
  });
}
