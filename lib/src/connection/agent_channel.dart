import 'dart:async';

/// JSON messages exchanged with an agent session.
abstract class AgentChannel {
  /// Incoming agent events.
  Stream<Map<String, dynamic>> get dataStream;

  /// Sends one event to the agent.
  Future<void> sendMessage(Map<String, dynamic> message);
}

/// Forwards [dataStream] and [sendMessage] to whichever channel is attached.
class SwitchableAgentChannel implements AgentChannel {
  // Sync so a message and a disconnect queued on the transport in the same
  // turn are still delivered in that order. An extra async hop would let the
  // disconnect run before the message that was added first.
  final _incoming = StreamController<Map<String, dynamic>>.broadcast(
    sync: true,
  );
  AgentChannel? _current;
  StreamSubscription<Map<String, dynamic>>? _subscription;

  /// Listens to [channel] until the next [attach] or [close].
  void attach(AgentChannel channel) {
    _subscription?.cancel();
    _current = channel;
    _subscription = channel.dataStream.listen(
      (message) {
        if (!_incoming.isClosed) {
          _incoming.add(message);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!_incoming.isClosed) {
          _incoming.addError(error, stackTrace);
        }
      },
    );
  }

  @override
  Stream<Map<String, dynamic>> get dataStream => _incoming.stream;

  @override
  Future<void> sendMessage(Map<String, dynamic> message) {
    final current = _current;
    if (current == null) {
      throw StateError('Not connected to agent');
    }
    return current.sendMessage(message);
  }

  /// Stops forwarding and closes [dataStream].
  void close() {
    _subscription?.cancel();
    _subscription = null;
    _current = null;
    if (!_incoming.isClosed) {
      _incoming.close();
    }
  }
}
