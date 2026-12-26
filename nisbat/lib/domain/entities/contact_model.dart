import 'package:hive/hive.dart';

part 'contact_model.g.dart';

@HiveType(typeId: 1)
class ContactModel extends HiveObject {
  ContactModel({
    required this.peerId,
    required this.publicKeyBase64,
    this.nickname = '',
    required this.lastSeen,
    this.displayName,
  });

  @HiveField(0)
  final String peerId;

  @HiveField(1)
  final String publicKeyBase64;

  // Reserved for older readers. New private overrides live in local_nicknames.
  @HiveField(2)
  final String nickname;

  @HiveField(3)
  final int lastSeen;

  @HiveField(4)
  final String? displayName;
}
