// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'message_queue_manager.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

QueuedMessage _$QueuedMessageFromJson(Map<String, dynamic> json) =>
    QueuedMessage(
      id: json['id'] as String,
      peerId: json['peerId'] as String,
      type: json['type'] as String,
      content: json['content'] as String,
      createdAt: (json['createdAt'] as num).toInt(),
      updatedAt: (json['updatedAt'] as num).toInt(),
      sequence: (json['sequence'] as num).toInt(),
      priority: json['priority'] == null
          ? MessagePriority.normal
          : _priorityFromJson(json['priority']),
      state: json['state'] == null
          ? DeliveryState.created
          : _stateFromJson(json['state']),
      retryCount: (json['retryCount'] as num?)?.toInt() ?? 0,
      maxRetries: (json['maxRetries'] as num?)?.toInt() ?? 12,
      nextAttemptAt: (json['nextAttemptAt'] as num?)?.toInt(),
      mimeType: json['mimeType'] as String?,
    );

Map<String, dynamic> _$QueuedMessageToJson(QueuedMessage instance) =>
    <String, dynamic>{
      'id': instance.id,
      'peerId': instance.peerId,
      'type': instance.type,
      'content': instance.content,
      'createdAt': instance.createdAt,
      'updatedAt': instance.updatedAt,
      'sequence': instance.sequence,
      'priority': _priorityToJson(instance.priority),
      'state': _stateToJson(instance.state),
      'retryCount': instance.retryCount,
      'maxRetries': instance.maxRetries,
      'nextAttemptAt': instance.nextAttemptAt,
      'mimeType': instance.mimeType,
    };
