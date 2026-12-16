import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'group_chat.dart';
import 'trip_stats.dart';

/// The chat screen of the open group.
class ChatPage extends StatefulWidget {
  const ChatPage({super.key, required this.chat, required this.groupName});

  final GroupChat chat;
  final String groupName;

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
                        child: Text('Сообщений пока нет. Без сети сообщение подождёт '
                            'в телефоне и уйдёт, когда появится связь.', textAlign: TextAlign.center),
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
                            ? 'ждёт сети'
                            : '${formatClock(m.writtenAt)}${_dayNote(m.writtenAt)}';
                        return Align(
                          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                          child: GestureDetector(
                            onLongPress: m.pending ? () => _askCancel(m) : null,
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
                                  Text(m.body, style: t.bodyLarge),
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
                          ),
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 8, 8),
              child: Row(
                children: [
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
