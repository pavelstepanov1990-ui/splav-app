import 'package:material_ui/material_ui.dart';

import 'profile.dart';

/// A round photo, or the first letter of the name on a colour when there is
/// no photo (or it cannot load, for example with no network).
class UserAvatar extends StatelessWidget {
  const UserAvatar({super.key, this.url, this.name, this.color, this.radius = 18});

  final String? url;
  final String? name;
  final Color? color;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = color ?? scheme.primaryContainer;
    final fg = color == null ? scheme.onPrimaryContainer : Colors.white;
    final n = name?.trim() ?? '';
    final letter = Text(
      n.isEmpty ? '?' : n.characters.first.toUpperCase(),
      style: TextStyle(color: fg, fontWeight: FontWeight.w600, fontSize: radius * 0.9),
    );
    final u = url;
    return CircleAvatar(
      radius: radius,
      backgroundColor: bg,
      child: u == null
          ? letter
          : ClipOval(
              child: Image.network(
                u,
                width: radius * 2,
                height: radius * 2,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => letter,
              ),
            ),
    );
  }
}

/// A card about a group member: photo, name and what they chose to share.
Future<void> showMemberProfile(
  BuildContext context, {
  required String name,
  MemberProfile? profile,
  String? avatarUrl,
  Color? color,
  String? note,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (ctx) {
      final t = Theme.of(ctx).textTheme;
      final p = profile;
      final facts = <(IconData, String)>[
        if (p?.age != null && p!.age! > 0 && p.age! < 120) (Icons.cake_outlined, formatAge(p.age!)),
        if (p?.gender != null) (Icons.person_outline, p!.gender!.label),
        if (p?.profession != null) (Icons.work_outline, p!.profession!),
        if (p?.hobbies != null) (Icons.favorite_outline, p!.hobbies!),
        if (p?.phone != null) (Icons.phone_outlined, p!.phone!),
      ];
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              UserAvatar(url: avatarUrl, name: name, color: color, radius: 48),
              const SizedBox(height: 12),
              Text(name, style: t.titleLarge, textAlign: TextAlign.center),
              if (note != null) Text(note, style: t.bodySmall, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              if (facts.isEmpty)
                Text(
                  p == null ? 'Без аккаунта: о себе ничего не рассказал' : 'О себе пока ничего не рассказал',
                  style: t.bodyMedium,
                ),
              for (final (icon, text) in facts)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(icon),
                  title: SelectableText(text),
                ),
            ],
          ),
        ),
      );
    },
  );
}
