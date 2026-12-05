import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:elevenlabs_agents/elevenlabs_agents.dart';
import 'package:elevenlabs_agents/src/connection/livekit_manager.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// LiveKitManager that connects without a server and records the messages
/// the client sends.
class _RecordingLiveKitManager extends LiveKitManager {
  final _data = StreamController<Map<String, dynamic>>.broadcast();
  final _disconnects = StreamController<String>.broadcast();
  final _roomReady = StreamController<void>.broadcast();
  final _speaking = StreamController<bool>.broadcast();
  final sent = <Map<String, dynamic>>[];

  @override
  Stream<Map<String, dynamic>> get dataStream => _data.stream;

  @override
  Stream<String> get disconnectStream => _disconnects.stream;

  @override
  Stream<void> get roomReadyStream => _roomReady.stream;

  @override
  Stream<bool> get speakingStateStream => _speaking.stream;

  @override
  Future<void> connect(String serverUrl, String token) async {
    _roomReady.add(null);
  }

  @override
  Future<void> sendMessage(Map<String, dynamic> message) async {
    sent.add(message);
  }

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> dispose() async {
    await _data.close();
    await _disconnects.close();
    await _roomReady.close();
    await _speaking.close();
  }

  Map<String, dynamic> get initiation => sent.singleWhere(
        (m) => m['type'] == 'conversation_initiation_client_data',
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ConversationClient.startSession environment', () {
    late _RecordingLiveKitManager manager;
    late ConversationClient client;

    setUp(() {
      manager = _RecordingLiveKitManager();
      client = ConversationClient.withLiveKitManager(liveKitManager: manager);
    });

    tearDown(() async {
      await client.endSession();
      await manager.dispose();
    });

    test('puts the environment on the initiation message', () async {
      await client.startSession(
        conversationToken: 'token',
        environment: 'staging',
      );

      expect(manager.initiation['environment'], 'staging');
    });

    test('leaves environment off the initiation message by default', () async {
      await client.startSession(conversationToken: 'token');

      expect(manager.initiation.containsKey('environment'), isFalse);
    });

    test('sends the environment for a public agent too', () async {
      final tokenRequests = <Uri>[];
      final httpClient = MockClient((request) async {
        tokenRequests.add(request.url);
        return http.Response(jsonEncode({'token': 'token'}), 200);
      });

      await http.runWithClient(
        () => client.startSession(agentId: 'agent', environment: 'staging'),
        () => httpClient,
      );

      expect(tokenRequests.single.queryParameters['environment'], 'staging');
      expect(manager.initiation['environment'], 'staging');
    });
  });
}
