import 'dart:io';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:flutter/foundation.dart';
import '../../../data/local/hive_service.dart';

class ProtectedImage extends StatefulWidget {
  ProtectedImage({required this.path}) : super(key: ValueKey(path));
  final String path;
  @override
  State<ProtectedImage> createState() => _ProtectedImageState();
}

class _ProtectedImageState extends State<ProtectedImage> {
  late final _bytes = HiveService.instance.attachments.bytes(File(widget.path));
  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
        future: _bytes,
        builder: (_, result) {
          if (result.hasError) return const Icon(Icons.broken_image);
          if (!result.hasData) return const CircularProgressIndicator();
          return Image.memory(result.data!,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const Icon(Icons.broken_image));
        },
      );
}

class MediaViewerScreen extends StatefulWidget {
  const MediaViewerScreen({
    super.key,
    required this.path,
    required this.type,
    required this.heroTag,
  });

  final String path;
  final String type;
  final String heroTag;

  @override
  State<MediaViewerScreen> createState() => _MediaViewerScreenState();
}

class _MediaViewerScreenState extends State<MediaViewerScreen> {
  VideoPlayerController? _controller;
  File? _playback;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    if (widget.type == 'video') {
      _openVideo();
    }
  }

  Future<void> _openVideo() async {
    try {
      final file =
          await HiveService.instance.attachments.playback(File(widget.path));
      if (!mounted) {
        await file.delete();
        return;
      }
      _playback = file;
      final player = VideoPlayerController.file(file);
      _controller = player;
      await player.initialize();
      if (mounted) setState(() {});
    } catch (_) {
      await _closeVideo();
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _closeVideo() async {
    final player = _controller;
    final file = _playback;
    _controller = null;
    _playback = null;
    try {
      await player?.dispose();
    } finally {
      if (file != null && await file.exists()) await file.delete();
    }
  }

  @override
  void dispose() {
    _closeVideo();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        backgroundColor: colorScheme.surface,
        foregroundColor: colorScheme.onSurface,
      ),
      body: Center(
        child: widget.type == 'image'
            ? Hero(
                tag: widget.heroTag,
                child: InteractiveViewer(
                  child: ProtectedImage(path: widget.path),
                ),
              )
            : _buildVideoPlayer(context),
      ),
      floatingActionButton: widget.type == 'video' && _controller != null
          ? FloatingActionButton.large(
              onPressed: () {
                if (_controller!.value.isPlaying) {
                  _controller!.pause();
                } else {
                  _controller!.play();
                }
                setState(() {});
              },
              backgroundColor: colorScheme.primaryContainer,
              foregroundColor: colorScheme.onPrimaryContainer,
              child: Icon(_controller!.value.isPlaying
                  ? Icons.pause
                  : Icons.play_arrow),
            )
          : null,
    );
  }

  Widget _buildVideoPlayer(BuildContext context) {
    if (_failed) return const Text('Unable to open video');
    final colorScheme = Theme.of(context).colorScheme;
    if (_controller == null || !_controller!.value.isInitialized) {
      return CircularProgressIndicator(color: colorScheme.primary);
    }

    return AspectRatio(
      aspectRatio: _controller!.value.aspectRatio,
      child: VideoPlayer(_controller!),
    );
  }
}
