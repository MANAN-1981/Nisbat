enum NotificationType {
  directMessage,
  unknown,
}

class NotificationPayload {
  NotificationPayload({
    required this.type,
    required this.senderId,
    required this.messageId,
    this.createdAt,
  });

  final NotificationType type;
  final String senderId;
  final String messageId;
  final DateTime? createdAt;

  // A push and a direct delivery for the same message update one notification.
  int get notificationId {
    if (messageId.isEmpty) {
      return DateTime.now().microsecondsSinceEpoch & 0x7fffffff;
    }
    var value = 0;
    for (final code in '$senderId/$messageId'.codeUnits) {
      value = (value * 31 + code) & 0x7fffffff;
    }
    return value;
  }

  static NotificationType _parseType(String? raw) {
    switch (raw) {
      case 'direct_message':
      case 'directMessage':
        return NotificationType.directMessage;
      default:
        return NotificationType.unknown;
    }
  }

  factory NotificationPayload.fromData(Map<String, dynamic> data) {
    return NotificationPayload(
      type: _parseType(data['type']?.toString()),
      senderId: data['senderId']?.toString() ??
          data['peerId']?.toString() ??
          data['sender_id']?.toString() ??
          '',
      messageId:
          data['messageId']?.toString() ?? data['msgId']?.toString() ?? '',
      createdAt: data['createdAt'] != null
          ? DateTime.tryParse(data['createdAt'].toString())
          : null,
    );
  }

  Map<String, String> toMap() => <String, String>{
        'type': type == NotificationType.directMessage
            ? 'direct_message'
            : 'unknown',
        'senderId': senderId,
        'messageId': messageId,
        if (createdAt != null) 'createdAt': createdAt!.toIso8601String(),
      };
}
