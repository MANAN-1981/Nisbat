import 'package:flutter/material.dart';

import '../../media/screens/media_viewer_screen.dart';
import '../../../domain/entities/message_model.dart';
import 'message_bubble.dart';

class MediaMessageBubble extends StatelessWidget {
  const MediaMessageBubble({super.key, required this.message});

  final MessageModel message;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final tag = '${message.peerId}/${message.isMe}/${message.id}';

    return Align(
      alignment: message.isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 280),
        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
        padding: const EdgeInsets.all(8),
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
          children: [
            message.type == 'image'
                ? InkWell(
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => MediaViewerScreen(
                            path: message.content,
                            type: message.type,
                            heroTag: tag,
                          ),
                        ),
                      );
                    },
                    child: Hero(
                      tag: tag,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: ProtectedImage(path: message.content),
                      ),
                    ),
                  )
                : InkWell(
                    onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                            builder: (_) => MediaViewerScreen(
                                path: message.content,
                                type: message.type,
                                heroTag: tag))),
                    child: Stack(
                      alignment: Alignment.center,
                      children: <Widget>[
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: AspectRatio(
                            aspectRatio: 16 / 9,
                            child: Container(
                                color: colorScheme.surfaceContainerHighest),
                          ),
                        ),
                        CircleAvatar(
                          backgroundColor: colorScheme.primaryContainer,
                          child: Icon(
                            Icons.play_arrow,
                            color: colorScheme.onPrimaryContainer,
                          ),
                        ),
                      ],
                    )),
            const SizedBox(height: 4),
            MessageFooter(message: message),
          ],
        ),
      ),
    );
  }
}
