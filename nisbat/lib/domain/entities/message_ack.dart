import 'package:hive/hive.dart';

part 'message_ack.g.dart';

@HiveType(typeId: 3)
enum AckState {
  @HiveField(0)
  pending,
  @HiveField(1)
  sent,
  @HiveField(2)
  delivered,
  @HiveField(3)
  failed,
  @HiveField(4)
  read;

  bool get isDelivered => this == delivered || this == read;
}

@HiveType(typeId: 4)
class MessageAck extends HiveObject {
  MessageAck({
    required this.messageId,
    required this.fromPeerId,
    required this.toPeerId,
    required this.sentAt,
    this.deliveredAt,
    this.state = AckState.pending,
    this.failureReason,
  });

  @HiveField(0)
  final String messageId;

  @HiveField(1)
  final String fromPeerId;

  @HiveField(2)
  final String toPeerId;

  @HiveField(3)
  final int sentAt;

  @HiveField(4)
  final int? deliveredAt;

  @HiveField(5)
  final AckState state;

  @HiveField(6)
  final String? failureReason;

  MessageAck copyWith({
    AckState? state,
    int? deliveredAt,
    String? failureReason,
  }) {
    return MessageAck(
      messageId: messageId,
      fromPeerId: fromPeerId,
      toPeerId: toPeerId,
      sentAt: sentAt,
      deliveredAt: deliveredAt ?? this.deliveredAt,
      state: state ?? this.state,
      failureReason: failureReason ?? this.failureReason,
    );
  }
}
