import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';

import '../../../data/local/hive_service.dart';
import '../../../domain/entities/contact_model.dart';
import '../../../domain/entities/message_model.dart';
import '../../chat/screens/chat_screen.dart';
import '../../pairing/screens/qr_scan_screen.dart';
import '../../settings/screens/profile_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _index = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maybeShowReleaseIntro();
    });
  }

  Future<void> _maybeShowReleaseIntro() async {
    final hive = context.read<HiveService>();
    final packageInfo = await PackageInfo.fromPlatform();
    final currentVersion = packageInfo.version.trim();
    if (currentVersion.isEmpty || !mounted) {
      return;
    }

    final seenVersion = hive.getLastSeenReleaseVersion();
    if (seenVersion == currentVersion) {
      return;
    }

    final content = _buildReleaseIntroContent(
      currentVersion: currentVersion,
      seenVersion: seenVersion,
    );

    await _showReleaseIntroDialog(content);
    if (!mounted) {
      return;
    }
    await hive.setLastSeenReleaseVersion(currentVersion);
  }

  _ReleaseIntroContent _buildReleaseIntroContent({
    required String currentVersion,
    required String? seenVersion,
  }) {
    final isFirstInstall = seenVersion == null || seenVersion.trim().isEmpty;
    if (isFirstInstall) {
      return const _ReleaseIntroContent(
        title: 'Welcome to Nisbat ✨',
        subtitle: 'Private messaging, built for speed and security.',
        highlights: <String>[
          'End-to-end encrypted peer messaging',
          'Fast QR contact pairing',
          'Photo and video sharing',
          'Offline queue + automatic retry',
          'Local app lock with biometric support',
          'Custom local nicknames for contacts',
        ],
      );
    }

    switch (currentVersion) {
      case '2.0.0':
        return const _ReleaseIntroContent(
          title: 'What\'s new in 2.0.0 🚀',
          subtitle: 'Major reliability and messaging improvements.',
          highlights: <String>[
            'Smarter chat connection handling and retry behavior',
            'Notification tap opens the right chat after unlock',
            'Improved active chat presence indicators',
            'Better media/message ordering consistency',
            'Cleaner startup experience and onboarding polish',
          ],
        );
      default:
        return _ReleaseIntroContent(
          title: 'Updated to $currentVersion 🎉',
          subtitle: 'Your app has been upgraded successfully.',
          highlights: const <String>[
            'Performance and stability improvements',
            'Refined chat and notification behavior',
            'General bug fixes and UX polish',
          ],
        );
    }
  }

  Future<void> _showReleaseIntroDialog(_ReleaseIntroContent content) async {
    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: false,
      barrierLabel: 'Release notes',
      barrierColor: Colors.black54,
      transitionDuration: const Duration(milliseconds: 320),
      pageBuilder: (dialogContext, _, __) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        final textTheme = Theme.of(dialogContext).textTheme;

        return SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Material(
                color: Colors.transparent,
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 20),
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
                  decoration: BoxDecoration(
                    color: colorScheme.surface,
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: <BoxShadow>[
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.18),
                        blurRadius: 24,
                        offset: const Offset(0, 12),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(content.title,
                          style: textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w800)),
                      const SizedBox(height: 6),
                      Text(content.subtitle, style: textTheme.bodyMedium),
                      const SizedBox(height: 14),
                      ...content.highlights.map(
                        (item) => Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              const Padding(
                                padding: EdgeInsets.only(top: 2),
                                child: Icon(Icons.check_circle_rounded,
                                    size: 18, color: Colors.green),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                  child:
                                      Text(item, style: textTheme.bodyMedium)),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: SizedBox(
                          height: 30,
                          child: TextButton.icon(
                            style: TextButton.styleFrom(
                              foregroundColor: colorScheme.onSurfaceVariant,
                              textStyle: textTheme.labelSmall,
                              visualDensity: VisualDensity.compact,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                            ),
                            onPressed: () => Navigator.of(dialogContext).pop(),
                            icon: const Icon(Icons.close_rounded, size: 14),
                            label: const Text('Close'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        final curved =
            CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.92, end: 1.0).animate(curved),
            child: child,
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final hiveService = context.read<HiveService>();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Nisbat'),
        backgroundColor: colorScheme.surface,
        foregroundColor: colorScheme.onSurface,
        actions: <Widget>[
          IconButton(
            onPressed: () => setState(() => _index = 1),
            icon: const Icon(Icons.person),
          ),
        ],
      ),
      body: _index == 0
          ? ValueListenableBuilder<Box<ContactModel>>(
              valueListenable: hiveService.contactsBox.listenable(),
              builder: (context, contactsBox, _) {
                return ValueListenableBuilder<Box<MessageModel>>(
                  valueListenable: hiveService.messagesBox.listenable(),
                  builder: (context, messagesBox, __) {
                    return ValueListenableBuilder<Box<int>>(
                      valueListenable: hiveService.chatReadBox.listenable(),
                      builder: (context, readBox, ___) {
                        return ValueListenableBuilder<Box<String>>(
                          valueListenable:
                              hiveService.localNicknamesBox.listenable(),
                          builder: (context, _, ____) {
                            final contacts = contactsBox.values
                                .whereType<ContactModel>()
                                .toList(growable: false);

                            if (contacts.isEmpty) {
                              return Center(
                                child: Text('No contacts yet',
                                    style: textTheme.bodyMedium),
                              );
                            }

                            // Fold history once rather than scanning and sorting it for every contact.
                            final latest = <String, MessageModel>{};
                            final unread = <String, int>{};
                            for (final row in messagesBox.values) {
                              final peer = _normalizePeerId(row.peerId);
                              final previous = latest[peer];
                              if (previous == null ||
                                  hiveService.compareMessages(row, previous) >
                                      0) {
                                latest[peer] = row;
                              }
                              if (!row.isMe &&
                                  hiveService.timelineTimestamp(row) >
                                      (readBox.get(peer) ?? 0)) {
                                unread[peer] = (unread[peer] ?? 0) + 1;
                              }
                            }
                            final chatItems = contacts.map((contact) {
                              final peer = _normalizePeerId(contact.peerId);
                              return _ChatListItem(
                                  contact: contact,
                                  lastMessage: latest[peer],
                                  unreadCount: unread[peer] ?? 0);
                            }).toList(growable: false)
                              ..sort((a, b) {
                                final aTs = a.lastMessage == null
                                    ? a.contact.lastSeen
                                    : hiveService
                                        .timelineTimestamp(a.lastMessage!);
                                final bTs = b.lastMessage == null
                                    ? b.contact.lastSeen
                                    : hiveService
                                        .timelineTimestamp(b.lastMessage!);
                                return bTs.compareTo(aTs);
                              });

                            return ListView.builder(
                              itemCount: chatItems.length,
                              itemBuilder: (context, index) {
                                final item = chatItems[index];
                                final contact = item.contact;
                                final displayName =
                                    hiveService.resolveDisplayNameForPeer(
                                  contact.peerId,
                                  fallbackName: contact.nickname,
                                );
                                final lastMessage = item.lastMessage;
                                final unreadCount = item.unreadCount;
                                final trailingTimestamp =
                                    _formatChatListTimestamp(lastMessage == null
                                        ? contact.lastSeen
                                        : hiveService
                                            .timelineTimestamp(lastMessage));

                                return Card(
                                  child: ListTile(
                                    onTap: () {
                                      Navigator.of(context).push(
                                          MaterialPageRoute<void>(
                                              builder: (_) => ChatScreen(
                                                  contact: contact)));
                                    },
                                    onLongPress: () =>
                                        _showContactActions(context, contact),
                                    leading: CircleAvatar(
                                      backgroundColor:
                                          colorScheme.primaryContainer,
                                      foregroundColor:
                                          colorScheme.onPrimaryContainer,
                                      child: Text(displayName.isEmpty
                                          ? '?'
                                          : displayName[0].toUpperCase()),
                                    ),
                                    title: Text(displayName,
                                        style: textTheme.labelLarge),
                                    subtitle: Text(
                                      _messagePreview(lastMessage),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: textTheme.bodySmall,
                                    ),
                                    trailing: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.end,
                                      children: <Widget>[
                                        Text(
                                          trailingTimestamp,
                                          style: textTheme.bodySmall,
                                        ),
                                        const SizedBox(height: 6),
                                        if (unreadCount > 0)
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 8, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: Colors.green,
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                            ),
                                            constraints: const BoxConstraints(
                                                minWidth: 24),
                                            child: Text(
                                              unreadCount > 99
                                                  ? '99+'
                                                  : unreadCount.toString(),
                                              textAlign: TextAlign.center,
                                              style: textTheme.labelSmall
                                                  ?.copyWith(
                                                color: Colors.white,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            );
                          },
                        );
                      },
                    );
                  },
                );
              },
            )
          : const ProfileScreen(),
      floatingActionButton: _index == 0
          ? FloatingActionButton.large(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const QRScanScreen()),
                );
              },
              backgroundColor: colorScheme.primaryContainer,
              foregroundColor: colorScheme.onPrimaryContainer,
              child: const Icon(Icons.qr_code_scanner),
            )
          : null,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        destinations: const <NavigationDestination>[
          NavigationDestination(icon: Icon(Icons.chat_bubble), label: 'Chats'),
          NavigationDestination(icon: Icon(Icons.person), label: 'Profile'),
        ],
        onDestinationSelected: (value) => setState(() => _index = value),
      ),
    );
  }

  Future<void> _showContactActions(
      BuildContext context, ContactModel contact) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ListTile(
                leading: const Icon(Icons.edit),
                title: const Text('Edit local nickname'),
                onTap: () => Navigator.of(context).pop('edit_nickname'),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Delete contact'),
                onTap: () => Navigator.of(context).pop('delete_contact'),
              ),
            ],
          ),
        );
      },
    );

    if (!context.mounted) {
      return;
    }

    if (action == 'edit_nickname') {
      await _showEditNicknameDialog(context, contact);
      return;
    }

    if (action == 'delete_contact') {
      await _showDeleteDialog(context, contact);
    }
  }

  Future<void> _showEditNicknameDialog(
      BuildContext context, ContactModel contact) async {
    final hive = context.read<HiveService>();
    final initialValue =
        hive.getLocalNickname(contact.peerId) ?? contact.nickname;
    String draft = initialValue;

    final save = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Local nickname'),
          content: TextFormField(
            initialValue: initialValue,
            autofocus: true,
            maxLength: 40,
            decoration: const InputDecoration(
              hintText: 'Enter nickname',
            ),
            onChanged: (value) => draft = value,
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Save'),
            ),
          ],
        );
      },
    );

    if (save == true) {
      await hive.setLocalNickname(contact.peerId, draft);
    }
  }

  Future<void> _showDeleteDialog(
      BuildContext context, ContactModel contact) async {
    await showDialog<void>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Delete contact'),
          content: Text('Remove ${contact.nickname} from contacts?'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton.tonal(
              onPressed: () async {
                final hive = context.read<HiveService>();
                final navigator = Navigator.of(context);
                await hive.contactsBox.delete(contact.peerId);
                await hive.clearChatReadState(contact.peerId);
                if (!context.mounted) {
                  return;
                }
                navigator.pop();
              },
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );
  }

  String _messagePreview(MessageModel? message) {
    if (message == null) {
      return 'Tap to chat';
    }

    switch (message.type) {
      case 'image':
        return message.isMe ? 'You: 📷 Photo' : '📷 Photo';
      case 'video':
        return message.isMe ? 'You: 🎥 Video' : '🎥 Video';
      case 'text':
      default:
        return message.isMe ? 'You: ${message.content}' : message.content;
    }
  }

  String _formatChatListTimestamp(int timestamp) {
    final dt = DateTime.fromMillisecondsSinceEpoch(timestamp);
    final now = DateTime.now();
    final isToday =
        dt.year == now.year && dt.month == now.month && dt.day == now.day;
    if (isToday) {
      final hour12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
      final minute = dt.minute.toString().padLeft(2, '0');
      final amPm = dt.hour >= 12 ? 'PM' : 'AM';
      return '$hour12:$minute $amPm';
    }

    const months = <String>[
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec'
    ];
    return '${months[dt.month - 1]} ${dt.day}';
  }

  String _normalizePeerId(String value) => value.trim().toLowerCase();
}

class _ChatListItem {
  const _ChatListItem({
    required this.contact,
    required this.lastMessage,
    required this.unreadCount,
  });

  final ContactModel contact;
  final MessageModel? lastMessage;
  final int unreadCount;
}

class _ReleaseIntroContent {
  const _ReleaseIntroContent({
    required this.title,
    required this.subtitle,
    required this.highlights,
  });

  final String title;
  final String subtitle;
  final List<String> highlights;
}
