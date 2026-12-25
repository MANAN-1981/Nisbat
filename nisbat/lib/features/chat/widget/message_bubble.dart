import 'package:flutter/material.dart';

import '../../../domain/entities/message_model.dart';

class MessageBubble extends StatelessWidget {
  const MessageBubble({super.key, required this.message});

  final MessageModel message;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Align(
      alignment: message.isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: message.isMe
              ? colorScheme.primaryContainer
              : colorScheme.secondaryContainer,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(16),
            topRight: const Radius.circular(16),
            bottomLeft: Radius.circular(message.isMe ? 16 : 4),
            bottomRight: Radius.circular(message.isMe ? 4 : 16),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: <Widget>[
            Text(
              message.content,
              style: textTheme.bodyMedium?.copyWith(
                color: message.isMe
                    ? colorScheme.onPrimaryContainer
                    : colorScheme.onSecondaryContainer,
              ),
            ),
            const SizedBox(height: 4),
            MessageFooter(message: message),
          ],
        ),
      ),
    );
  }
}

class MessageFooter extends StatelessWidget {
  const MessageFooter({super.key, required this.message});

  final MessageModel message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (icon, color, label) = switch (message.status) {
      'read' => (Icons.done_all, const Color(0xff00843d), 'Seen'),
      'delivered' => (Icons.done_all, Colors.black, 'Delivered, unread'),
      'failed' => (Icons.error_outline, Colors.red.shade800, 'Send failed'),
      _ => (Icons.done, Colors.black, 'Waiting for delivery'),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(_formatTimestamp(message.timestamp),
            style: theme.textTheme.bodySmall?.copyWith(
              color: message.isMe
                  ? theme.colorScheme.onPrimaryContainer
                  : theme.colorScheme.onSecondaryContainer,
            )),
        if (message.isMe) ...[
          const SizedBox(width: 5),
          Tooltip(
            message: label,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 3),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.94),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, size: 18, color: color),
            ),
          ),
        ],
      ],
    );
  }

  String _formatTimestamp(int timestamp) {
    final date = DateTime.fromMillisecondsSinceEpoch(timestamp);
    final h = date.hour.toString().padLeft(2, '0');
    final m = date.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}
