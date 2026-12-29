import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import '../../version.dart';
import 'agent_channel.dart';

/// WebSocket subprotocol the conversation service expects.
const textConversationProtocol = 'convai';

/// Public text-conversation socket for [agentId].
///
/// [apiEndpoint] is the HTTPS API origin (`https://api.elevenlabs.io`). The
/// socket uses the matching `wss` (or `ws`) origin.
Uri publicTextConversationUri({
  required String apiEndpoint,
  required String agentId,
  String? environment,
  String version = packageVersion,
}) {
  final origin = _webSocketOrigin(apiEndpoint);
  return Uri.parse('$origin/v1/convai/conversation').replace(
    queryParameters: {
      'agent_id': agentId,
      'source': 'flutter_sdk',
      'version': version,
      if (environment != null) 'environment': environment,
    },
  );
}

/// Adds the SDK source query to a signed text-conversation [signedUrl].
///
/// Existing `source` and `version` values are kept. [environment] is set when
/// provided.
Uri signedTextConversationUri({
  required String signedUrl,
  String? environment,
  String version = packageVersion,
}) {
  final uri = Uri.parse(signedUrl);
  final params = Map<String, String>.from(uri.queryParameters);
  params.putIfAbsent('source', () => 'flutter_sdk');
  params.putIfAbsent('version', () => version);
  if (environment != null) {
    params['environment'] = environment;
  }
  return uri.replace(queryParameters: params);
}

String _webSocketOrigin(String apiEndpoint) {
  var endpoint = apiEndpoint;
  while (endpoint.endsWith('/')) {
    endpoint = endpoint.substring(0, endpoint.length - 1);
  }
  if (endpoint.startsWith('https://')) {
    return 'wss://${endpoint.substring('https://'.length)}';
  }
  if (endpoint.startsWith('http://')) {
    return 'ws://${endpoint.substring('http://'.length)}';
  }
  return endpoint;
}

/// An open text-conversation socket.
abstract class TextSocket {
  /// Completes when the socket is ready to send.
  Future<void> get ready;

  /// Incoming frames. Text frames are strings.
  Stream<dynamic> get messages;

  /// Close code after the socket has closed, when the platform reports one.
  int? get closeCode;

  /// Sends one text frame.
  void send(String text);

  /// Closes the socket.
  Future<void> close();
}

/// Opens a [TextSocket]. Tests substitute a fake.
abstract class TextSocketFactory {
  /// Opens [uri] with [protocols].
  Future<TextSocket> open(Uri uri, {required List<String> protocols});
}

/// Opens the platform WebSocket.
class PlatformTextSocketFactory implements TextSocketFactory {
  /// Creates a factory that uses `package:web_socket_channel`.
  const PlatformTextSocketFactory();

  @override
  Future<TextSocket> open(Uri uri, {required List<String> protocols}) async {
    final channel = WebSocketChannel.connect(uri, protocols: protocols);
    return _ChannelTextSocket(channel);
  }
}

class _ChannelTextSocket implements TextSocket {
  _ChannelTextSocket(this._channel);

  final WebSocketChannel _channel;

  @override
  Future<void> get ready => _channel.ready;

  @override
  Stream<dynamic> get messages => _channel.stream;

  @override
  int? get closeCode => _channel.closeCode;

  @override
  void send(String text) => _channel.sink.add(text);

  @override
  Future<void> close() => _channel.sink.close();
}

/// Text-only agent transport.
///
/// LiveKit drops a room that publishes no audio, so a text session uses this
/// socket instead of a room. Nothing here opens a microphone.
class TextConversationConnection implements AgentChannel {
  /// Creates a connection that opens sockets with [sockets].
  TextConversationConnection({TextSocketFactory? sockets})
      : _sockets = sockets ?? const PlatformTextSocketFactory();

  final TextSocketFactory _sockets;
  final _dataController = StreamController<Map<String, dynamic>>.broadcast();
  final _disconnectController = StreamController<String>.broadcast();

  TextSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  bool _localClose = false;
  bool _ended = false;

  @override
  Stream<Map<String, dynamic>> get dataStream => _dataController.stream;

  /// Emits `agent` for a normal server close and `error` otherwise.
  ///
  /// A local [disconnect] does not emit.
  Stream<String> get disconnectStream => _disconnectController.stream;

  /// Connects to [uri] and waits until the socket is ready to send.
  ///
  /// Listens before waiting so a message that arrives with the handshake is
  /// not dropped.
  Future<void> connect(Uri uri) async {
    await disconnect();
    _localClose = false;
    _ended = false;

    final socket = await _sockets.open(
      uri,
      protocols: const [textConversationProtocol],
    );
    _socket = socket;
    _subscription = socket.messages.listen(
      _onData,
      onError: (Object error, StackTrace _) {
        _fail(socket, 'error');
      },
      onDone: () {
        final code = socket.closeCode;
        _fail(socket, code == 1000 ? 'agent' : 'error');
      },
    );

    try {
      await socket.ready;
    } catch (error) {
      await disconnect();
      rethrow;
    }
  }

  @override
  Future<void> sendMessage(Map<String, dynamic> message) async {
    final socket = _socket;
    if (socket == null) {
      throw StateError('Not connected to agent');
    }
    socket.send(jsonEncode(message));
  }

  /// Closes the socket without reporting a disconnect.
  Future<void> disconnect() async {
    _localClose = true;
    final subscription = _subscription;
    final socket = _socket;
    _subscription = null;
    _socket = null;
    await subscription?.cancel();
    if (socket != null) {
      try {
        await socket.close();
      } catch (error) {
        // The session is already going away.
      }
    }
  }

  /// Closes the socket and the streams.
  Future<void> dispose() async {
    await disconnect();
    if (!_dataController.isClosed) {
      await _dataController.close();
    }
    if (!_disconnectController.isClosed) {
      await _disconnectController.close();
    }
  }

  void _onData(dynamic event) {
    if (_dataController.isClosed) return;

    final String raw;
    if (event is String) {
      raw = event;
    } else if (event is List<int>) {
      raw = utf8.decode(event);
    } else {
      return;
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        _dataController.add(decoded);
      } else if (decoded is Map) {
        _dataController.add(Map<String, dynamic>.from(decoded));
      }
    } on FormatException catch (error) {
      _dataController.addError(
        Exception('Failed to decode message data: $error'),
      );
    }
  }

  void _fail(TextSocket socket, String reason) {
    if (_localClose || _ended || !identical(_socket, socket)) return;
    _ended = true;
    if (!_disconnectController.isClosed) {
      _disconnectController.add(reason);
    }
  }
}
