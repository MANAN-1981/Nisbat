// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'message_ack.dart';

// **************************************************************************
// TypeAdapterGenerator
// **************************************************************************

class MessageAckAdapter extends TypeAdapter<MessageAck> {
  @override
  final int typeId = 4;

  @override
  MessageAck read(BinaryReader reader) {
    final numOfFields = reader.readByte();
    final fields = <int, dynamic>{
      for (int i = 0; i < numOfFields; i++) reader.readByte(): reader.read(),
    };
    return MessageAck(
      messageId: fields[0] as String,
      fromPeerId: fields[1] as String,
      toPeerId: fields[2] as String,
      sentAt: fields[3] as int,
      deliveredAt: fields[4] as int?,
      state: fields[5] as AckState,
      failureReason: fields[6] as String?,
    );
  }

  @override
  void write(BinaryWriter writer, MessageAck obj) {
    writer
      ..writeByte(7)
      ..writeByte(0)
      ..write(obj.messageId)
      ..writeByte(1)
      ..write(obj.fromPeerId)
      ..writeByte(2)
      ..write(obj.toPeerId)
      ..writeByte(3)
      ..write(obj.sentAt)
      ..writeByte(4)
      ..write(obj.deliveredAt)
      ..writeByte(5)
      ..write(obj.state)
      ..writeByte(6)
      ..write(obj.failureReason);
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessageAckAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}

class AckStateAdapter extends TypeAdapter<AckState> {
  @override
  final int typeId = 3;

  @override
  AckState read(BinaryReader reader) {
    switch (reader.readByte()) {
      case 0:
        return AckState.pending;
      case 1:
        return AckState.sent;
      case 2:
        return AckState.delivered;
      case 3:
        return AckState.failed;
      case 4:
        return AckState.read;
      default:
        return AckState.pending;
    }
  }

  @override
  void write(BinaryWriter writer, AckState obj) {
    switch (obj) {
      case AckState.pending:
        writer.writeByte(0);
        break;
      case AckState.sent:
        writer.writeByte(1);
        break;
      case AckState.delivered:
        writer.writeByte(2);
        break;
      case AckState.failed:
        writer.writeByte(3);
        break;
      case AckState.read:
        writer.writeByte(4);
        break;
    }
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AckStateAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}
