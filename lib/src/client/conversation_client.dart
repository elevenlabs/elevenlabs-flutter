import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart' as livekit;
import '../models/conversation_status.dart';
import '../models/conversation_config.dart';
import '../models/callbacks.dart';
import '../tools/client_tools.dart';
import '../connection/agent_channel.dart';
import '../connection/livekit_manager.dart';
import '../connection/text_conversation.dart';
import '../connection/token_service.dart';
import '../messaging/message_handler.dart';
import '../messaging/message_sender.dart';
import '../utils/overrides.dart';

/// Main client for managing conversations with ElevenLabs agents
class ConversationClient extends ChangeNotifier {
  // Services
  late final TokenService _tokenService;
  late final LiveKitManager _liveKitManager;
  late final TextConversationConnection _textConnection;
  late final SwitchableAgentChannel _messages;
  late final MessageHandler _messageHandler;
  late final MessageSender _messageSender;

  // Configuration
  final String? _apiEndpoint;
  final String? _websocketUrl;
  final TextSocketFactory? _textSockets;
  final ConversationCallbacks? _callbacks;
  final Map<String, ClientTool>? _clientTools;

  // State
  ConversationStatus _status = ConversationStatus.disconnected;
  ConversationMode _mode = ConversationMode.listening;
  bool _isSpeaking = false;
  String? _conversationId;
  int _lastFeedbackEventId = 0;
  bool _overridesSent = false;
  bool _textOnlySession = false;

  StreamSubscription<livekit.ConnectionState>? _stateSubscription;
  StreamSubscription<bool>? _speakingSubscription;
  StreamSubscription<String>? _disconnectSubscription;

  /// Current connection status
  ConversationStatus get status => _status;

  /// Whether the agent is currently speaking
  bool get isSpeaking => _isSpeaking;

  /// Current conversation ID
  String? get conversationId => _conversationId;

  /// Whether the microphone is muted
  bool get isMuted => _liveKitManager.isMuted;

  /// Whether feedback can be sent for the last agent response
  bool get canSendFeedback =>
      _messageHandler.currentEventId != _lastFeedbackEventId &&
      _status == ConversationStatus.connected;

  /// Creates a new conversation client
  ConversationClient({
    String? apiEndpoint,
    String? websocketUrl,
    ConversationCallbacks? callbacks,
    Map<String, ClientTool>? clientTools,
  }) : this.withLiveKitManager(
          apiEndpoint: apiEndpoint,
          websocketUrl: websocketUrl,
          callbacks: callbacks,
          clientTools: clientTools,
          liveKitManager: LiveKitManager(),
        );

  /// Creates a conversation client on top of the given [liveKitManager].
  ///
  /// [textSockets] replaces the platform text-conversation socket. Tests use
  /// it to avoid opening a network connection.
  @visibleForTesting
  ConversationClient.withLiveKitManager({
    String? apiEndpoint,
    String? websocketUrl,
    ConversationCallbacks? callbacks,
    Map<String, ClientTool>? clientTools,
    required LiveKitManager liveKitManager,
    TextSocketFactory? textSockets,
  })  : _apiEndpoint = apiEndpoint,
        _websocketUrl = websocketUrl,
        _textSockets = textSockets,
        _callbacks = callbacks,
        _clientTools = clientTools {
    _initializeServices(liveKitManager);
  }

  void _initializeServices(LiveKitManager liveKitManager) {
    _tokenService = TokenService(apiEndpoint: _apiEndpoint);
    _liveKitManager = liveKitManager;
    _textConnection = TextConversationConnection(sockets: _textSockets);
    _messages = SwitchableAgentChannel();
    _messageHandler = MessageHandler(
      callbacks: _enhancedCallbacks,
      liveKit: _messages,
      clientTools: _clientTools,
    );
    _messageSender = MessageSender(_messages);
  }

  /// Enhanced callbacks that include internal state management
  ConversationCallbacks get _enhancedCallbacks {
    final callbacks = _callbacks;
    return ConversationCallbacks(
      onDisconnect: callbacks?.onDisconnect,
      onStatusChange: callbacks?.onStatusChange,
      onError: callbacks?.onError,
      onMessage: callbacks?.onMessage,
      onModeChange: callbacks?.onModeChange,
      onAudio: callbacks?.onAudio,
      onVadScore: callbacks?.onVadScore,
      onInterruption: callbacks?.onInterruption,
      onAgentChatResponsePart: callbacks?.onAgentChatResponsePart,
      onConversationMetadata: (metadata) {
        _conversationId = metadata.conversationId;
        notifyListeners();
        callbacks?.onConnect?.call(conversationId: metadata.conversationId);
        callbacks?.onConversationMetadata?.call(metadata);
      },
      onAsrInitiationMetadata: callbacks?.onAsrInitiationMetadata,
      onCanSendFeedbackChange: ({required bool canSendFeedback}) {
        notifyListeners(); // Notify UI that feedback state changed
        callbacks?.onCanSendFeedbackChange?.call(
          canSendFeedback: canSendFeedback,
        );
      },
      onUnhandledClientToolCall: callbacks?.onUnhandledClientToolCall,
      onMcpToolCall: callbacks?.onMcpToolCall,
      onMcpConnectionStatus: callbacks?.onMcpConnectionStatus,
      onAgentToolResponse: callbacks?.onAgentToolResponse,
      onDebug: callbacks?.onDebug,
      onEndCallRequested: () {
        // Agent requested to end the call - trigger session end
        _endSession('agent');
        callbacks?.onEndCallRequested?.call();
      },
      onTentativeUserTranscript: callbacks?.onTentativeUserTranscript,
      onUserTranscript: callbacks?.onUserTranscript,
      onAgentResponseCorrection: callbacks?.onAgentResponseCorrection,
      onTentativeAgentResponse: callbacks?.onTentativeAgentResponse,
    );
  }

  /// Starts a new conversation session
  ///
  /// A voice session needs [agentId] or [conversationToken]:
  /// - Use [agentId] for public agents (a LiveKit token is fetched)
  /// - Use [conversationToken] for private agents (token from your backend)
  ///
  /// [textOnly] opens the text conversation WebSocket and does not create a
  /// LiveKit room or a microphone track, so the platform does not prompt for
  /// microphone permission. A LiveKit room with no audio is dropped, which is
  /// why this does not stay on LiveKit. It sends `text_only: true`. Pass
  /// [agentId] for a public agent, or [signedUrl] for a private one.
  /// [conversationToken] is a LiveKit token and is not used for text-only.
  ///
  /// The default, `textOnly: false`, publishes the microphone. A later voice
  /// call is a new session. [ConversationSettingsOverrides.textOnly] on its
  /// own only changes the initiation message.
  Future<void> startSession({
    String? agentId,
    String? conversationToken,
    String? signedUrl,
    String? userId,
    String? environment,
    ConversationOverrides? overrides,
    Map<String, dynamic>? customLlmExtraBody,
    Map<String, dynamic>? dynamicVariables,
    bool textOnly = false,
  }) async {
    if (_status != ConversationStatus.disconnected) {
      throw StateError('Session already active');
    }

    if (textOnly) {
      if (agentId == null && signedUrl == null) {
        throw ArgumentError(
          'A text-only session needs agentId or signedUrl. '
          'conversationToken is a LiveKit voice token.',
        );
      }
    } else if (signedUrl != null) {
      throw ArgumentError('signedUrl is only used when textOnly is true');
    } else if (agentId == null && conversationToken == null) {
      throw ArgumentError(
        'Either agentId or conversationToken must be provided',
      );
    }

    try {
      // Ensure clean state (important for hot-reload and multiple sessions)
      _overridesSent = false;
      _textOnlySession = textOnly;

      _setStatus(ConversationStatus.connecting);

      if (textOnly) {
        await _startTextSession(
          agentId: agentId,
          signedUrl: signedUrl,
          userId: userId,
          environment: environment,
          overrides: overrides,
          customLlmExtraBody: customLlmExtraBody,
          dynamicVariables: dynamicVariables,
        );
      } else {
        await _startVoiceSession(
          agentId: agentId,
          conversationToken: conversationToken,
          userId: userId,
          environment: environment,
          overrides: overrides,
          customLlmExtraBody: customLlmExtraBody,
          dynamicVariables: dynamicVariables,
        );
      }

      _setStatus(ConversationStatus.connected);
    } catch (e) {
      // Drop the transport before reporting the error. onError may start
      // another session, and that has to outlive this cleanup.
      await _cleanup();
      _setStatus(ConversationStatus.disconnected);
      _callbacks?.onError?.call('Failed to start session', e);
      rethrow;
    }
  }

  Future<void> _startTextSession({
    required String? agentId,
    required String? signedUrl,
    required String? userId,
    required String? environment,
    required ConversationOverrides? overrides,
    required Map<String, dynamic>? customLlmExtraBody,
    required Map<String, dynamic>? dynamicVariables,
  }) async {
    final Uri uri;
    if (signedUrl != null) {
      uri = signedTextConversationUri(
        signedUrl: signedUrl,
        environment: environment,
      );
    } else if (agentId != null) {
      uri = publicTextConversationUri(
        apiEndpoint: _apiEndpoint ?? 'https://api.elevenlabs.io',
        agentId: agentId,
        environment: environment,
      );
    } else {
      throw ArgumentError(
        'A text-only session needs agentId or signedUrl. '
        'conversationToken is a LiveKit voice token.',
      );
    }

    _messages.attach(_textConnection);
    await _cancelTransportListeners();
    _disconnectSubscription =
        _textConnection.disconnectStream.listen(_endSession);
    _messageHandler.startListening();
    await _textConnection.connect(uri);
    await _sendOverrides(
      userId: userId,
      overrides: _overridesForSession(textOnly: true, overrides: overrides),
      customLlmExtraBody: customLlmExtraBody,
      dynamicVariables: dynamicVariables,
    );
  }

  Future<void> _startVoiceSession({
    required String? agentId,
    required String? conversationToken,
    required String? userId,
    required String? environment,
    required ConversationOverrides? overrides,
    required Map<String, dynamic>? customLlmExtraBody,
    required Map<String, dynamic>? dynamicVariables,
  }) async {
    // Get token and WebSocket URL
    late final String token;
    if (conversationToken != null) {
      // Private agent - use provided token
      token = conversationToken;
    } else if (agentId != null) {
      // Public agent - fetch token
      final result = await _tokenService.fetchToken(
        agentId: agentId,
        environment: environment,
      );
      token = result.token;
    } else {
      throw ArgumentError(
        'Either agentId or conversationToken must be provided',
      );
    }

    final wsUrl = _websocketUrl ?? 'wss://livekit.rtc.elevenlabs.io';

    _messages.attach(_liveKitManager);
    await _cancelTransportListeners();
    _disconnectSubscription =
        _liveKitManager.disconnectStream.listen(_endSession);
    _speakingSubscription = _liveKitManager.speakingStateStream.listen((
      isSpeaking,
    ) {
      _mode =
          isSpeaking ? ConversationMode.speaking : ConversationMode.listening;
      _isSpeaking = isSpeaking;
      notifyListeners();
      _callbacks?.onModeChange?.call(mode: _mode);
    });

    // Start message handling
    _messageHandler.startListening();

    // Start waiting for room ready event BEFORE connecting.
    // Attach an error handler so that if connect() fails or the session is
    // torn down before the room becomes ready, the roomReady controller
    // closing without emitting doesn't surface "Bad state: No element" as an
    // unhandled async error. The real failure is reported via connect()'s
    // throw and the disconnect handler.
    final roomReadyFuture =
        _liveKitManager.roomReadyStream.first.catchError((Object _) {});

    // Connect to LiveKit (will emit roomReady event when done)
    await _liveKitManager.connect(wsUrl, token);

    // Wait for room to be fully ready and send overrides
    await roomReadyFuture;
    await _sendOverrides(
      userId: userId,
      overrides: overrides,
      customLlmExtraBody: customLlmExtraBody,
      dynamicVariables: dynamicVariables,
    );
  }

  Future<void> _cancelTransportListeners() async {
    await _disconnectSubscription?.cancel();
    _disconnectSubscription = null;
    await _speakingSubscription?.cancel();
    _speakingSubscription = null;
  }

  /// Ends the current conversation session
  Future<void> endSession() => _endSession('user');

  /// Tears the session down and reports its end once, with [reason]
  ///
  /// The status moves to disconnecting before the first await, so an end
  /// reported while another is in progress is dropped.
  Future<void> _endSession(String reason) async {
    if (_status == ConversationStatus.disconnected ||
        _status == ConversationStatus.disconnecting) {
      return;
    }

    try {
      _setStatus(ConversationStatus.disconnecting);
      await _cleanup();
      _handleDisconnection(reason);
    } catch (e) {
      _callbacks?.onError?.call('Error ending session', e);
      _setStatus(ConversationStatus.disconnected);
    }
  }

  /// Sends a text message to the agent
  void sendUserMessage(String text) {
    _ensureConnected();
    _messageSender.sendUserMessage(text).catchError((e) {
      _callbacks?.onError?.call('Failed to send message', e);
    });
  }

  /// Sends a contextual update to the agent
  void sendContextualUpdate(String text) {
    _ensureConnected();
    _messageSender.sendContextualUpdate(text).catchError((e) {
      _callbacks?.onError?.call('Failed to send contextual update', e);
    });
  }

  /// Sends a user activity signal
  void sendUserActivity() {
    _ensureConnected();
    _messageSender.sendUserActivity().catchError((e) {
      _callbacks?.onError?.call('Failed to send user activity', e);
    });
  }

  /// Sends feedback for the last agent response
  void sendFeedback({required bool isPositive}) {
    _ensureConnected();

    if (!canSendFeedback) {
      _callbacks?.onError?.call('Cannot send feedback at this time', null);
      return;
    }

    final eventId = _messageHandler.currentEventId;
    _lastFeedbackEventId = eventId;
    notifyListeners();
    _callbacks?.onCanSendFeedbackChange?.call(canSendFeedback: false);

    _messageSender
        .sendFeedback(isPositive: isPositive, eventId: eventId)
        .catchError((e) {
      _callbacks?.onError?.call('Failed to send feedback', e);
    });
  }

  /// Sets the microphone mute state.
  ///
  /// A text-only session has no microphone. Start a voice session to publish
  /// one.
  Future<void> setMicMuted(bool muted) async {
    if (_textOnlySession) {
      _callbacks?.onError?.call(
        'Microphone is unavailable during a text-only session',
        null,
      );
      return;
    }
    try {
      await _liveKitManager.setMicMuted(muted);
      notifyListeners();
    } catch (e) {
      _callbacks?.onError?.call('Failed to set mic mute state', e);
    }
  }

  /// Toggles the microphone mute state.
  ///
  /// A text-only session has no microphone. Start a voice session to publish
  /// one.
  Future<void> toggleMute() async {
    if (_textOnlySession) {
      _callbacks?.onError?.call(
        'Microphone is unavailable during a text-only session',
        null,
      );
      return;
    }
    try {
      await _liveKitManager.toggleMute();
      notifyListeners();
    } catch (e) {
      _callbacks?.onError?.call('Failed to toggle mute', e);
    }
  }

  void _setStatus(ConversationStatus newStatus) {
    if (_status != newStatus) {
      _status = newStatus;
      notifyListeners();
      _callbacks?.onStatusChange?.call(status: newStatus);
    }
  }

  void _ensureConnected() {
    if (_status != ConversationStatus.connected) {
      throw StateError('Not connected to agent');
    }
  }

  void _handleDisconnection(String reason) {
    _callbacks?.onDisconnect?.call(DisconnectionDetails(reason: reason));
    _setStatus(ConversationStatus.disconnected);
  }

  /// A text-only start tells the agent `text_only: true`. Other overrides are
  /// kept. A voice start returns [overrides] unchanged, including when the
  /// caller already set [ConversationSettingsOverrides.textOnly].
  ConversationOverrides? _overridesForSession({
    required bool textOnly,
    ConversationOverrides? overrides,
  }) {
    if (!textOnly) {
      return overrides;
    }

    final conversation = overrides?.conversation;
    return ConversationOverrides(
      agent: overrides?.agent,
      tts: overrides?.tts,
      client: overrides?.client,
      conversation: ConversationSettingsOverrides(
        maxDurationSeconds: conversation?.maxDurationSeconds,
        turnTimeoutSeconds: conversation?.turnTimeoutSeconds,
        textOnly: true,
      ),
    );
  }

  /// Sends the conversation initiation overrides message
  Future<void> _sendOverrides({
    String? userId,
    ConversationOverrides? overrides,
    Map<String, dynamic>? customLlmExtraBody,
    Map<String, dynamic>? dynamicVariables,
  }) async {
    // Guard against sending overrides multiple times
    // This can happen during hot-reload when old stream listeners persist
    if (_overridesSent) {
      return;
    }

    _overridesSent = true;

    final config = ConversationConfig(
      userId: userId,
      overrides: overrides,
      customLlmExtraBody: customLlmExtraBody,
      dynamicVariables: dynamicVariables,
    );

    final overridesMessage = constructOverrides(config);

    try {
      await _messages.sendMessage(overridesMessage);
    } catch (e) {
      _overridesSent = false; // Reset flag on error so retry is possible
      _callbacks?.onError?.call('Failed to send overrides', e);
      rethrow;
    }
  }

  Future<void> _cleanup() async {
    await _stateSubscription?.cancel();
    _stateSubscription = null;

    await _speakingSubscription?.cancel();
    _speakingSubscription = null;

    await _disconnectSubscription?.cancel();
    _disconnectSubscription = null;

    _messageHandler.stopListening();
    await _textConnection.disconnect();
    await _liveKitManager.disconnect();

    _conversationId = null;
    _lastFeedbackEventId = 0;
    _overridesSent = false; // Reset for next session
    _textOnlySession = false;
  }

  @override
  void dispose() {
    _cleanup();
    _messageHandler.dispose();
    _messages.close();
    _textConnection.dispose().ignore();
    _liveKitManager.dispose().ignore();
    super.dispose();
  }
}
