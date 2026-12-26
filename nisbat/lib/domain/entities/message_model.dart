import 'package:hive/hive.dart';

part 'message_model.g.dart';

@HiveType(typeId: 2)
class MessageModel extends HiveObject {
  MessageModel({
    required this.id,
    required this.peerId,
    required this.type,
    required this.content,
    required this.timestamp,
    required this.isMe,
    this.sequence = 0,
    this.status = 'sent',
    this.receivedAt,
  });

  @HiveField(0)
  final String id;

  @HiveField(1)
  final String peerId;

  @HiveField(2)
  final String type;

  @HiveField(3)
  final String content;

  @HiveField(4)
  final int timestamp;

  @HiveField(5)
  final bool isMe;

  @HiveField(6, defaultValue: 'sent')
  String status;

  @HiveField(7, defaultValue: 0)
  final int sequence;

  // Arrival on this device, independent of a delayed sender's timestamp.
  @HiveField(8)
  int? receivedAt;

  bool get isDelivered => status == 'delivered' || status == 'read';
}
