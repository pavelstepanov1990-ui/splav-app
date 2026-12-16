import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import 'group_chat.dart';

/// Photo or video tile inside a chat bubble. Tap opens it full screen.
class ChatMediaTile extends StatelessWidget {
  const ChatMediaTile({super.key, required this.chat, required this.media});

  final GroupChat chat;
  final ChatMedia media;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<File?>(
      future: chat.localFile(media),
      builder: (context, snap) {
        final file = snap.data;
        final url = chat.mediaUrl(media);
        final Widget inner;
        if (media.kind == MediaKind.photo) {
          inner = file != null
              ? Image.file(file, fit: BoxFit.cover, cacheWidth: 600)
              : url != null
                  ? Image.network(url,
                      fit: BoxFit.cover,
                      cacheWidth: 600,
                      loadingBuilder: (_, child, p) => p == null ? child : const _Placeholder(icon: Icons.photo),
                      errorBuilder: (_, _, _) => const _Placeholder(icon: Icons.cloud_off, text: 'фото загрузится, когда будет сеть'))
                  : const _Placeholder(icon: Icons.photo);
        } else {
          inner = _VideoCover(media: media);
        }
        return GestureDetector(
          onTap: () {
            if (file == null && url == null) return;
            Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => media.kind == MediaKind.photo
                  ? PhotoPage(file: file, url: url)
                  : VideoPage(file: file, url: url),
            ));
          },
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(width: 220, height: 165, child: inner),
          ),
        );
      },
    );
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder({required this.icon, this.text});
  final IconData icon;
  final String? text;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.black12,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: Colors.black45),
          if (text != null) Text(text!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}

class _VideoCover extends StatelessWidget {
  const _VideoCover({required this.media});
  final ChatMedia media;

  @override
  Widget build(BuildContext context) {
    final parts = [
      if (media.durationMs != null) '${(media.durationMs! / 1000).round()} с',
      if (media.bytes != null) '${(media.bytes! / 1024 / 1024).toStringAsFixed(1).replaceAll('.', ',')} МБ',
    ];
    return Container(
      color: Colors.black87,
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.play_circle_fill, color: Colors.white, size: 48),
          Text(['Видео', ...parts].join(' · '), style: const TextStyle(color: Colors.white)),
        ],
      ),
    );
  }
}

/// A photo full screen, pinch to zoom.
class PhotoPage extends StatelessWidget {
  const PhotoPage({super.key, this.file, this.url});
  final File? file;
  final String? url;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white),
      body: Center(
        child: InteractiveViewer(
          maxScale: 5,
          child: file != null
              ? Image.file(file!)
              : Image.network(url!,
                  loadingBuilder: (_, child, p) =>
                      p == null ? child : const CircularProgressIndicator(color: Colors.white),
                  errorBuilder: (_, _, _) =>
                      const Text('Нет сети, фото не загрузилось', style: TextStyle(color: Colors.white))),
        ),
      ),
    );
  }
}

/// A video full screen. Plays from the phone if it is our own, otherwise
/// streams it (needs a signal).
class VideoPage extends StatefulWidget {
  const VideoPage({super.key, this.file, this.url});
  final File? file;
  final String? url;

  @override
  State<VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<VideoPage> {
  late final VideoPlayerController _c = widget.file != null
      ? VideoPlayerController.file(widget.file!)
      : VideoPlayerController.networkUrl(Uri.parse(widget.url!));
  String? _error;

  @override
  void initState() {
    super.initState();
    _c.initialize().then((_) {
      if (!mounted) return;
      setState(() {});
      _c.play();
    }, onError: (Object _) {
      if (mounted) setState(() => _error = 'Видео не загрузилось. Нужна сеть.');
    });
    _c.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ready = _c.value.isInitialized;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white),
      body: Center(
        child: _error != null
            ? Text(_error!, style: const TextStyle(color: Colors.white))
            : !ready
                ? const CircularProgressIndicator(color: Colors.white)
                : GestureDetector(
                    onTap: () => _c.value.isPlaying ? _c.pause() : _c.play(),
                    child: AspectRatio(
                      aspectRatio: _c.value.aspectRatio,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          VideoPlayer(_c),
                          if (!_c.value.isPlaying)
                            const Icon(Icons.play_circle_fill, color: Colors.white70, size: 72),
                          Align(
                            alignment: Alignment.bottomCenter,
                            child: VideoProgressIndicator(_c, allowScrubbing: true),
                          ),
                        ],
                      ),
                    ),
                  ),
      ),
    );
  }
}

/// Reads how long a video on the phone is. Null if it cannot be read.
Future<Duration?> videoDuration(File file) async {
  final c = VideoPlayerController.file(file);
  try {
    await c.initialize();
    return c.value.duration;
  } on Object {
    return null;
  } finally {
    await c.dispose();
  }
}
