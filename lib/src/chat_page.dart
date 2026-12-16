import 'dart:async';
import 'dart:io';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'group_chat.dart';
import 'media_view.dart';
import 'trip_stats.dart';

/// The chat screen of the open group.
class ChatPage extends StatefulWidget {
  const ChatPage({
    super.key,
    required this.chat,
    required this.groupName,
    this.isLeader = false,
    this.avatarOf,
    this.onTapMember,
  });

  /// Photo (or letter) of the author shown next to others' messages.
  final Widget Function(String memberId, String name)? avatarOf;

  /// Opens the author's profile.
  final void Function(String memberId, String name)? onTapMember;

  final GroupChat chat;
  final String groupName;

  /// The leader can delete anyone's messages.
  final bool isLeader;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  Timer? _poll;
  int _shown = 0;

  @override
  void initState() {
    super.initState();
    widget.chat.addListener(_changed);
    widget.chat.markRead();
    widget.chat.sync();
    // While the chat is on screen, check for new messages often. This only
    // runs with the screen on, so it costs little next to the screen itself.
    _poll = Timer.periodic(const Duration(seconds: 15), (_) => widget.chat.sync());
  }

  @override
  void dispose() {
    _poll?.cancel();
    widget.chat.removeListener(_changed);
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    widget.chat.markRead();
    final count = widget.chat.messages.length;
    setState(() {});
    if (count != _shown) {
      _shown = count;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
      });
    }
  }

  final _picker = ImagePicker();
  bool _attaching = false;

  Future<void> _attach() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_camera),
              title: const Text('Снять фото'),
              onTap: () => Navigator.pop(ctx, 'photo_camera'),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library),
              title: const Text('Фото из галереи'),
              onTap: () => Navigator.pop(ctx, 'photo_gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.videocam),
              title: Text('Снять видео (до ${GroupChat.videoMaxDuration.inSeconds} с)'),
              onTap: () => Navigator.pop(ctx, 'video_camera'),
            ),
            ListTile(
              leading: const Icon(Icons.video_library),
              title: Text('Видео из галереи (до ${GroupChat.videoMaxDuration.inSeconds} с, до 25 МБ)'),
              onTap: () => Navigator.pop(ctx, 'video_gallery'),
            ),
          ],
        ),
      ),
    );
    if (choice == null) return;
    final source = choice.endsWith('camera') ? ImageSource.camera : ImageSource.gallery;
    setState(() => _attaching = true);
    try {
      String? error;
      if (choice.startsWith('photo')) {
        final x = await _picker.pickImage(
          source: source,
          maxWidth: GroupChat.photoMaxSide,
          maxHeight: GroupChat.photoMaxSide,
          imageQuality: GroupChat.photoQuality,
          requestFullMetadata: false,
        );
        if (x == null) return;
        error = await widget.chat.sendMedia(File(x.path), MediaKind.photo, caption: _takeCaption());
      } else {
        final x = await _picker.pickVideo(source: source, maxDuration: GroupChat.videoMaxDuration);
        if (x == null) return;
        final file = File(x.path);
        final duration = await videoDuration(file);
        error = await widget.chat.sendMedia(file, MediaKind.video, duration: duration, caption: _takeCaption());
      }
      if (error != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
      }
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Не получилось: $e')));
      }
    } finally {
      if (mounted) setState(() => _attaching = false);
    }
  }

  /// Text typed before attaching goes as the caption.
  String _takeCaption() {
    final t = _text.text;
    _text.clear();
    return t;
  }

  Future<void> _send() async {
    final text = _text.text;
    if (text.trim().isEmpty) return;
    _text.clear();
    await widget.chat.send(text);
  }

  @override
  Widget build(BuildContext context) {
    final chat = widget.chat;
    final messages = chat.messages;
    final t = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text('Чат: ${widget.groupName}')),
      body: SafeArea(
        child: Column(
          children: [
            if (chat.note != null)
              Container(
                width: double.infinity,
                color: Colors.amber.shade100,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Text(chat.note!, style: t.bodySmall),
              ),
            Expanded(
              child: messages.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'Сообщений пока нет. Можно писать, слать фото и короткие видео. '
                          'Без сети всё подождёт в телефоне и уйдёт, когда появится связь.',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.all(12),
                      itemCount: messages.length,
                      itemBuilder: (context, i) {
                        final m = messages[i];
                        final mine = m.memberId == chat.myId;
                        final when = m.pending
                            ? (m.media != null && !m.media!.uploaded ? 'ждёт сети, файл не отправлен' : 'ждёт сети')
                            : '${formatClock(m.writtenAt)}${_dayNote(m.writtenAt)}';
                        final avatar = mine ? null : widget.avatarOf?.call(m.memberId, m.name);
                        final bubble = GestureDetector(
                          onLongPress: m.pending
                              ? () => _askCancel(m)
                              : chat.canDelete(m, isLeader: widget.isLeader)
                              ? () => _askDelete(m)
                              : null,
                          child: Container(
                            constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.78),
                            margin: const EdgeInsets.symmetric(vertical: 3),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: mine ? scheme.primaryContainer : scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (!mine) Text(m.name, style: t.labelMedium?.copyWith(color: scheme.primary)),
                                if (m.media != null)
                                  Padding(
                                    padding: const EdgeInsets.symmetric(vertical: 4),
                                    child: ChatMediaTile(chat: chat, media: m.media!),
                                  ),
                                if (m.body.isNotEmpty) Text(m.body, style: t.bodyLarge),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (m.pending) const Icon(Icons.schedule, size: 12),
                                    if (m.pending) const SizedBox(width: 4),
                                    Text(when, style: t.bodySmall),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        );
                        return Align(
                          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                          child: avatar == null
                              ? bubble
                              : Row(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    GestureDetector(
                                      onTap: () => widget.onTapMember?.call(m.memberId, m.name),
                                      child: Padding(
                                        padding: const EdgeInsets.only(right: 6, bottom: 4),
                                        child: avatar,
                                      ),
                                    ),
                                    Flexible(child: bubble),
                                  ],
                                ),
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 8, 8),
              child: Row(
                children: [
                  _attaching
                      ? const Padding(
                          padding: EdgeInsets.all(12),
                          child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                        )
                      : IconButton(icon: const Icon(Icons.attach_file), tooltip: 'Фото или видео', onPressed: _attach),
                  Expanded(
                    child: TextField(
                      controller: _text,
                      minLines: 1,
                      maxLines: 4,
                      maxLength: 2000,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: const InputDecoration(hintText: 'Сообщение группе', counterText: ''),
                      onSubmitted: (_) => _send(),
                    ),
                  ),
                  IconButton(icon: const Icon(Icons.send), tooltip: 'Отправить', onPressed: _send),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _dayNote(DateTime t) {
    final l = t.toLocal();
    final now = DateTime.now();
    if (l.year == now.year && l.month == now.month && l.day == now.day) return '';
    return ', ${l.day.toString().padLeft(2, '0')}.${l.month.toString().padLeft(2, '0')}';
  }

  Future<void> _askDelete(ChatMessage m) async {
    final mine = m.memberId == widget.chat.myId;
    final what = m.media == null
        ? 'сообщение'
        : m.media!.kind == MediaKind.video
        ? 'видео'
        : 'фото';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(mine ? 'Удалить $what у всех?' : 'Удалить $what от ${m.name} у всех?'),
        content: const Text(
          'Оно пропадёт у всех участников группы, файл сотрётся с сервера. '
          'Без сети пропадёт здесь сразу, у остальных — когда появится связь.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (ok == true) await widget.chat.delete(m);
  }

  Future<void> _askCancel(ChatMessage m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Не отправлять это сообщение?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Оставить')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Не отправлять')),
        ],
      ),
    );
    if (ok == true) await widget.chat.cancel(m);
  }
}
