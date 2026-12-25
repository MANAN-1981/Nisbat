import 'dart:io';
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:provider/provider.dart';

import '../../../data/local/hive_service.dart';
import '../../../domain/entities/contact_model.dart';
import '../../../domain/entities/message_model.dart';
import '../../../services/p2p_service.dart';
import '../widget/media_message_bubble.dart';
import '../widget/message_bubble.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.contact, this.initialMessageId});

  final ContactModel contact;
  final String? initialMessageId;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  final TextEditingController _controller = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  P2PService? _p2pService;
  bool _didAttemptConnect = false;
  bool _presenceStarted = false;
  Timer? _presenceHeartbeatTimer;
  bool _messageTrackingInitialized = false;
  bool _isNearBottom = true;
  int _lastObservedIncomingTimestamp = 0;
  int _lastReadMarkedTimestamp = 0;
  int _pendingNewIncoming = 0;
  int _lastMessageCount = 0;
  String? _lastMessageId;
  double _lastViewInsetBottom = 0;
  final Map<String, GlobalKey> _messageKeys = <String, GlobalKey>{};
  String? _pendingScrollMessageId;
  bool _didScrollToInitial = false;
  final int _pageSize = 60;
  int _visibleCount = 60;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pendingScrollMessageId = widget.initialMessageId?.trim();
    _scrollController.addListener(_handleScrollPagination);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _p2pService ??= context.read<P2PService>();
    if (!_presenceStarted) {
      _presenceStarted = true;
      _startActiveChatPresence();
    }
    if (_didAttemptConnect) {
      return;
    }
    _didAttemptConnect = true;
    Future<void>.microtask(() async {
      if (!mounted) {
        return;
      }
      try {
        await context.read<P2PService>().ensureConnected(
              widget.contact.peerId,
              widget.contact.publicKeyBase64,
            );
      } catch (error) {
        if (!mounted) {
          return;
        }
        // Don't alarm the user — the background reconnect loop will
        // keep trying and the queue flush will deliver messages
        // as soon as the channel opens.
        debugPrint(
            'Initial connection attempt failed (will retry in background): $error');
      }
    });
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // Track keyboard inset changes at lifecycle level (safe timing)
    final viewInsetBottom = MediaQuery.of(context).viewInsets.bottom;
    final keyboardOpened = _lastViewInsetBottom <= 0 && viewInsetBottom > 0;
    _lastViewInsetBottom = viewInsetBottom;

    if (keyboardOpened && _isNearBottom) {
      debugPrint(
          '[CHAT SCROLL] Keyboard opened, user near bottom → scheduling scroll');
      _scheduleScrollToBottom(reason: 'keyboard-opened');
    }
  }

  @override
  void dispose() {
    _presenceHeartbeatTimer?.cancel();
    final p2p = _p2pService;
    if (p2p != null) {
      unawaited(p2p.clearActiveChatPeer(expectedPeerId: widget.contact.peerId));
    }
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    final p2p = _p2pService;
    if (p2p == null) {
      return;
    }
    if (state == AppLifecycleState.resumed) {
      _startActiveChatPresence();
      return;
    }

    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _presenceHeartbeatTimer?.cancel();
      unawaited(p2p.clearActiveChatPeer(expectedPeerId: widget.contact.peerId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final p2p = context.watch<P2PService>();
    final hive = context.read<HiveService>();
    final peerId = widget.contact.peerId;
    final peerViewingMyChatStream = p2p.watchPeerViewingMyChat(peerId);
    final normalizedPeerId = _normalizePeerId(peerId);

    return Scaffold(
      appBar: AppBar(
        title: ValueListenableBuilder<Box<String>>(
          valueListenable: hive.localNicknamesBox.listenable(),
          builder: (context, _, __) {
            final resolved = hive.resolveDisplayNameForPeer(
              peerId,
              fallbackName: widget.contact.nickname,
            );
            return Text(resolved);
          },
        ),
        backgroundColor: colorScheme.surface,
        foregroundColor: colorScheme.onSurface,
        actions: <Widget>[
          StreamBuilder<bool>(
            stream: peerViewingMyChatStream,
            initialData: false,
            builder: (context, snapshot) {
              final isViewing = snapshot.data ?? false;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Tooltip(
                  message: isViewing
                      ? 'Viewing this chat now'
                      : 'Not viewing this chat',
                  child: Icon(
                    Icons.circle,
                    size: 12,
                    color: isViewing ? Colors.green : Colors.red,
                  ),
                ),
              );
            },
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          Expanded(
            child: Stack(
              children: <Widget>[
                ValueListenableBuilder<Box<MessageModel>>(
                  valueListenable: hive.messagesBox.listenable(),
                  builder: (context, box, _) {
                    final currentPeerId = normalizedPeerId;
                    final allMessages = hive.getMessagesForPeerFromBox(
                        box.values, currentPeerId);
                    final messages = _applyPagination(allMessages);

                    _handleMessageListUpdated(messages, hive);

                    if (messages.isEmpty) {
                      return Center(
                        child: Text(
                          'No messages yet',
                          style: textTheme.bodyMedium,
                        ),
                      );
                    }

                    return NotificationListener<ScrollNotification>(
                      onNotification: (notification) {
                        if (notification.metrics.axis != Axis.vertical) {
                          return false;
                        }
                        _updateNearBottomFromMetrics(notification.metrics);
                        return false;
                      },
                      child: ListView.builder(
                        controller: _scrollController,
                        reverse: false,
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        itemCount: messages.length,
                        itemBuilder: (context, index) {
                          final msg = messages[index];
                          final key = _messageKeys.putIfAbsent(
                              msg.isMe ? 'out:${msg.id}' : 'in:${msg.id}',
                              () => GlobalKey());
                          _maybeScrollToTarget(messages);
                          final bubble = msg.type == 'text'
                              ? MessageBubble(message: msg)
                              : MediaMessageBubble(message: msg);
                          return KeyedSubtree(
                            key: key,
                            child: msg.isMe && msg.status == 'failed'
                                ? Column(children: [
                                    bubble,
                                    TextButton(
                                      onPressed: () =>
                                          p2p.retryMessage(peerId, msg.id),
                                      child: const Text('Retry send'),
                                    ),
                                  ])
                                : bubble,
                          );
                        },
                      ),
                    );
                  },
                ),
                if (_pendingNewIncoming > 0)
                  Positioned(
                    right: 16,
                    bottom: 16,
                    child: FloatingActionButton.extended(
                      heroTag: 'chat_new_messages_fab',
                      onPressed: _scrollToBottomAndClearNew,
                      icon: const Icon(Icons.arrow_downward),
                      label: Text('$_pendingNewIncoming new messages'),
                    ),
                  ),
              ],
            ),
          ),
          if (p2p.isSendingMedia)
            LinearProgressIndicator(
              value: p2p.sendProgress,
              color: colorScheme.primary,
              backgroundColor: colorScheme.surfaceContainerHighest,
            ),
          Container(
            color: colorScheme.surfaceContainerHigh,
            padding: const EdgeInsets.all(8),
            child: Row(
              children: <Widget>[
                IconButton(
                  onPressed: () => _pickAndSendFile(context),
                  icon: const Icon(Icons.attach_file),
                ),
                Expanded(
                  child: TextField(
                    controller: _controller,
                    decoration: const InputDecoration(
                      hintText: 'Message',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () async {
                    final text = _controller.text.trim();
                    if (text.isEmpty) {
                      return;
                    }
                    _controller.clear();
                    try {
                      await context
                          .read<P2PService>()
                          .sendTextMessage(widget.contact.peerId, text);
                    } catch (error) {
                      if (!context.mounted) return;
                      if (_controller.text.isEmpty) _controller.text = text;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                            content:
                                Text('Could not queue message. Please retry.')),
                      );
                    }
                  },
                  child: const Icon(Icons.send),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text('Encrypted P2P chat', style: textTheme.bodySmall),
          ),
        ],
      ),
    );
  }

  void _startActiveChatPresence() {
    final p2p = _p2pService;
    if (p2p == null) {
      return;
    }
    unawaited(p2p.setActiveChatPeer(widget.contact.peerId));
    _presenceHeartbeatTimer?.cancel();
    _presenceHeartbeatTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      unawaited(p2p.setActiveChatPeer(widget.contact.peerId));
    });
  }

  Future<void> _pickAndSendFile(BuildContext context) async {
    final result = await FilePicker.platform.pickFiles(type: FileType.media);
    if (result == null || result.files.single.path == null) {
      return;
    }
    if (!context.mounted) {
      return;
    }
    try {
      await context.read<P2PService>().sendMedia(
            widget.contact.peerId,
            File(result.files.single.path!),
          );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(error is P2PConnectionException
                ? error.message
                : 'Could not save the attachment. Check the file and free space.')),
      );
    }
  }

  void _handleMessageListUpdated(
      List<MessageModel> rawMessages, HiveService hive) {
    final messages = _applyPagination(List<MessageModel>.from(rawMessages));

    final lastMessageId = messages.isEmpty ? null : messages.last.id;
    final hasNewMessage = messages.length > _lastMessageCount ||
        (_lastMessageId != null && lastMessageId != _lastMessageId);

    if (!_messageTrackingInitialized) {
      debugPrint('[CHAT NEW] First load: ${messages.length} messages');
      _messageTrackingInitialized = true;
      _lastObservedIncomingTimestamp = _latestIncomingTimestamp(messages);
      _lastMessageCount = messages.length;
      _lastMessageId = lastMessageId;
      _markMessagesRead(messages, hive);
      _scheduleScrollToBottom(immediate: true, reason: 'first-load');
      return;
    }

    // Detect sent message (always scroll)
    bool hasSentMessage = false;
    if (hasNewMessage && messages.isNotEmpty) {
      final lastMessage = messages.last;
      if (lastMessage.isMe) {
        hasSentMessage = true;
        debugPrint('[CHAT NEW] Sent message detected → scroll to bottom');
      }
    }

    // Detect received message (scroll if near bottom, else show FAB)
    final newestIncoming = _latestIncomingTimestamp(messages);
    final newIncomingCount = messages
        .where((m) =>
            !m.isMe &&
            hive.timelineTimestamp(m) > _lastObservedIncomingTimestamp)
        .length;

    if (newestIncoming > _lastObservedIncomingTimestamp) {
      _lastObservedIncomingTimestamp = newestIncoming;
    }

    if (newIncomingCount > 0) {
      debugPrint(
          '[CHAT NEW] Received $newIncomingCount messages, near bottom=$_isNearBottom');
      if (_isNearBottom) {
        // User is reading recent messages, auto-scroll and mark read
        _pendingNewIncoming = 0;
        _scheduleScrollToBottom(reason: 'received-message-near-bottom');
        _markMessagesRead(messages, hive);
      } else {
        // User is reading old history, show FAB instead of interrupting
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) {
            return;
          }
          setState(() {
            _pendingNewIncoming += newIncomingCount;
          });
        });
      }
    }

    // Always scroll on sent message, regardless of scroll position
    if (hasSentMessage) {
      _pendingNewIncoming = 0;
      _scheduleScrollToBottom(reason: 'sent-message');
    }

    _lastMessageCount = messages.length;
    _lastMessageId = lastMessageId;
  }

  int _latestIncomingTimestamp(List<MessageModel> messages) {
    var ts = 0;
    for (final msg in messages) {
      final received = HiveService.instance.timelineTimestamp(msg);
      if (!msg.isMe && received > ts) {
        ts = received;
      }
    }
    return ts;
  }

  void _markMessagesRead(List<MessageModel> messages, HiveService hive) {
    final timestamp = _latestIncomingTimestamp(messages);
    if (timestamp <= _lastReadMarkedTimestamp) {
      return;
    }
    _lastReadMarkedTimestamp = timestamp;
    unawaited(hive.markChatRead(widget.contact.peerId, timestamp: timestamp));
  }

  void _updateNearBottomFromMetrics(ScrollMetrics metrics) {
    final nearBottom = (metrics.maxScrollExtent - metrics.pixels) <= 72;
    if (_isNearBottom == nearBottom) {
      return;
    }
    if (nearBottom) _readVisibleHistory();

    setState(() {
      _isNearBottom = nearBottom;
      if (_isNearBottom) {
        _pendingNewIncoming = 0;
      }
    });
  }

  void _scrollToBottomAndClearNew() {
    _readVisibleHistory();
    setState(() {
      _pendingNewIncoming = 0;
    });
    _scheduleScrollToBottom(reason: 'fab-pressed');
  }

  void _readVisibleHistory() {
    final hive = context.read<HiveService>();
    _markMessagesRead(hive.getMessagesForPeer(widget.contact.peerId), hive);
  }

  void _scheduleScrollToBottom(
      {bool immediate = false, String reason = 'unknown'}) {
    debugPrint(
        '[CHAT SCROLL] Scheduling scroll: reason=$reason, immediate=$immediate');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      _jumpOrAnimateToBottom(immediate: immediate, reason: reason);
    });
  }

  List<MessageModel> _applyPagination(List<MessageModel> messages) {
    if (messages.length <= _visibleCount) {
      return messages;
    }
    return messages.sublist(messages.length - _visibleCount);
  }

  void _handleScrollPagination() {
    if (!_scrollController.hasClients) {
      return;
    }
    if (_scrollController.position.pixels <= 120) {
      _loadMoreMessages();
    }
  }

  void _loadMoreMessages() {
    setState(() {
      _visibleCount += _pageSize;
    });
  }

  void _maybeScrollToTarget(List<MessageModel> messages) {
    final targetId = _pendingScrollMessageId;
    if (targetId == null || targetId.isEmpty || _didScrollToInitial) {
      return;
    }
    final found = messages.any((m) => m.id == targetId);
    if (!found) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final key = _messageKeys['in:$targetId'] ?? _messageKeys['out:$targetId'];
      final context = key?.currentContext;
      if (context != null) {
        _didScrollToInitial = true;
        Scrollable.ensureVisible(
          context,
          alignment: 0.2,
          duration: const Duration(milliseconds: 300),
        );
      }
    });
  }

  void _jumpOrAnimateToBottom(
      {bool immediate = false, String reason = 'unknown'}) {
    if (!_scrollController.hasClients) {
      debugPrint(
          '[CHAT SCROLL] Failed: controller has no clients (reason=$reason)');
      return;
    }

    try {
      final maxExtent = _scrollController.position.maxScrollExtent;
      if (immediate) {
        _scrollController.jumpTo(maxExtent);
        debugPrint('[CHAT SCROLL] Jumped to bottom (reason=$reason)');
        return;
      }

      _scrollController.animateTo(
        maxExtent,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      );
      debugPrint('[CHAT SCROLL] Animated to bottom (reason=$reason)');
    } catch (e) {
      debugPrint('[CHAT SCROLL] Error animating scroll: $e (reason=$reason)');
    }
  }

  String _normalizePeerId(String value) => value.trim().toLowerCase();
}
