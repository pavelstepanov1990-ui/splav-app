import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_service.dart';
import 'avatar.dart';
import 'profile.dart';

/// "Профиль": photo and information about oneself. Only email is required
/// (it comes from signing in); everything else is optional.
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key, required this.auth, required this.api, this.onSaved, this.picker});

  final AuthService auth;
  final ProfileApi api;

  /// Called after the profile is saved (to update the name in groups).
  final Future<void> Function(Profile)? onSaved;
  final ImagePicker? picker;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  final _name = TextEditingController();
  final _year = TextEditingController();
  final _phone = TextEditingController();
  final _hobbies = TextEditingController();
  final _profession = TextEditingController();
  Gender? _gender;
  bool _showPhone = false;
  String? _avatarPath;

  Profile _loaded = const Profile();
  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _info;

  late final ImagePicker _picker = widget.picker ?? ImagePicker();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in [_name, _year, _phone, _hobbies, _profession]) {
      c.dispose();
    }
    super.dispose();
  }

  String get _userId => widget.auth.session!.userId;

  void _fill(Profile p) {
    _loaded = p;
    _name.text = p.name ?? widget.auth.session?.name ?? '';
    _year.text = p.birthYear?.toString() ?? '';
    _phone.text = p.phone ?? '';
    _hobbies.text = p.hobbies ?? '';
    _profession.text = p.profession ?? '';
    _gender = p.gender;
    _showPhone = p.showPhone;
    _avatarPath = p.avatarPath;
  }

  Future<void> _load() async {
    final cached = await widget.api.cached(_userId);
    if (cached != null && mounted) setState(() => _fill(cached));
    try {
      final token = await widget.auth.accessToken();
      if (token == null) return;
      final p = await widget.api.load(token, _userId);
      if (mounted) setState(() => _fill(p));
    } on ProfileException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Profile _fromForm() {
    String? t(TextEditingController c) => c.text.trim().isEmpty ? null : c.text.trim();
    return Profile(
      name: t(_name),
      avatarPath: _avatarPath,
      birthYear: int.tryParse(_year.text.trim()),
      gender: _gender,
      phone: t(_phone),
      showPhone: _showPhone && t(_phone) != null,
      hobbies: t(_hobbies),
      profession: t(_profession),
    );
  }

  String? _check(Profile p) {
    final y = p.birthYear;
    if (_year.text.trim().isNotEmpty && (y == null || y < 1920 || y > DateTime.now().year - 3)) {
      return 'Год рождения: четыре цифры, например 1990';
    }
    final phone = p.phone;
    if (phone != null && !RegExp(r'^[+\d][\d\s()\-]{5,24}$').hasMatch(phone)) {
      return 'Телефон: только цифры, пробелы и +, например +375 29 123-45-67';
    }
    return null;
  }

  Future<void> _run(Future<void> Function(String token) action) async {
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    try {
      final token = await widget.auth.accessToken();
      if (token == null) throw ProfileException('Войди в аккаунт ещё раз');
      await action(token);
    } on ProfileException catch (e) {
      _error = e.message;
    } on Object catch (e) {
      _error = 'Не получилось: $e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    final p = _fromForm();
    final problem = _check(p);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    await _run((token) async {
      await widget.api.save(token, _userId, p);
      _loaded = p;
      if (p.name != null && p.name != widget.auth.session?.name) {
        try {
          await widget.auth.updateName(p.name!);
        } on Object {
          // The profile has the name; the account copy can wait.
        }
      }
      await widget.onSaved?.call(p);
      _info = 'Профиль сохранён';
    });
  }

  Future<void> _pickPhoto(ImageSource source) async {
    final XFile? x;
    try {
      x = await _picker.pickImage(source: source, maxWidth: 512, maxHeight: 512, imageQuality: 85);
    } on PlatformException catch (e) {
      setState(
        () => _error = e.code.contains('denied')
            ? 'Нет доступа к ${source == ImageSource.camera ? 'камере' : 'фото'}. Разреши в Настройках телефона.'
            : 'Не получилось открыть фото: ${e.message ?? e.code}',
      );
      return;
    }
    if (x == null) return;
    final bytes = await x.readAsBytes();
    final png = x.name.toLowerCase().endsWith('.png');
    await _run((token) async {
      final old = _avatarPath;
      final path = await widget.api.uploadAvatar(token, _userId, bytes, png: png);
      // Save the photo at once, even if the rest of the form is not saved.
      final p = _loaded.copyWith(avatarPath: path);
      await widget.api.save(token, _userId, p);
      _loaded = p;
      _avatarPath = path;
      if (old != null) await widget.api.deleteAvatar(token, old);
      await widget.onSaved?.call(p);
      _info = 'Фото обновлено';
    });
  }

  Future<void> _removePhoto() async {
    final old = _avatarPath;
    if (old == null) return;
    await _run((token) async {
      final p = _loaded.copyWith(clearAvatar: true);
      await widget.api.save(token, _userId, p);
      _loaded = p;
      _avatarPath = null;
      await widget.api.deleteAvatar(token, old);
      await widget.onSaved?.call(p);
    });
  }

  void _photoMenu() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Выбрать из галереи'),
              onTap: () {
                Navigator.pop(ctx);
                _pickPhoto(ImageSource.gallery);
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('Сфотографировать'),
              onTap: () {
                Navigator.pop(ctx);
                _pickPhoto(ImageSource.camera);
              },
            ),
            if (_avatarPath != null)
              ListTile(
                leading: Icon(Icons.delete_outline, color: Colors.red.shade700),
                title: Text('Убрать фото', style: TextStyle(color: Colors.red.shade700)),
                onTap: () {
                  Navigator.pop(ctx);
                  _removePhoto();
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _note(String text, Color bg, Color fg) => Card(
    color: bg,
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Text(text, style: TextStyle(color: fg)),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final email = widget.auth.session?.email;
    return Scaffold(
      appBar: AppBar(title: const Text('Профиль')),
      body: SafeArea(
        child: AbsorbPointer(
          absorbing: _busy,
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              if (_busy || _loading) const LinearProgressIndicator(),
              if (_error != null) _note(_error!, Colors.red.shade50, Colors.red.shade900),
              if (_info != null) _note(_info!, Colors.green.shade50, Colors.green.shade900),
              Center(
                child: GestureDetector(
                  onTap: _photoMenu,
                  child: Stack(
                    children: [
                      UserAvatar(
                        url: _avatarPath == null ? null : widget.api.urlOf(_avatarPath!),
                        name: _name.text.isEmpty ? email : _name.text,
                        radius: 56,
                      ),
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: CircleAvatar(
                          radius: 18,
                          backgroundColor: Theme.of(context).colorScheme.primary,
                          child: const Icon(Icons.photo_camera, size: 18, color: Colors.white),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              TextButton(onPressed: _photoMenu, child: Text(_avatarPath == null ? 'Поставить фото' : 'Сменить фото')),
              if (email != null)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.email_outlined),
                  title: Text(email),
                  subtitle: const Text('Email из аккаунта, его видишь только ты'),
                ),
              const SizedBox(height: 8),
              Text('О себе (всё по желанию)', style: t.titleMedium),
              TextField(
                controller: _name,
                textCapitalization: TextCapitalization.words,
                maxLength: 60,
                decoration: const InputDecoration(labelText: 'Имя (так тебя видят в группах)', counterText: ''),
                onChanged: (_) => setState(() {}),
              ),
              TextField(
                controller: _year,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                decoration: InputDecoration(labelText: 'Год рождения', helperText: _ageHint()),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 12),
              Text('Пол', style: t.bodySmall),
              const SizedBox(height: 4),
              SegmentedButton<Gender?>(
                segments: [
                  for (final g in Gender.values) ButtonSegment(value: g, label: Text(g.label)),
                  const ButtonSegment(value: null, label: Text('Не указывать')),
                ],
                selected: {_gender},
                showSelectedIcon: false,
                onSelectionChanged: (s) => setState(() => _gender = s.first),
              ),
              TextField(
                controller: _profession,
                textCapitalization: TextCapitalization.sentences,
                maxLength: 100,
                decoration: const InputDecoration(labelText: 'Профессия', counterText: ''),
              ),
              TextField(
                controller: _hobbies,
                textCapitalization: TextCapitalization.sentences,
                maxLength: 500,
                minLines: 1,
                maxLines: 4,
                decoration: const InputDecoration(
                  labelText: 'Увлечения',
                  hintText: 'Например: сплавы, рыбалка, фото',
                  counterText: '',
                ),
              ),
              TextField(
                controller: _phone,
                keyboardType: TextInputType.phone,
                autofillHints: const [AutofillHints.telephoneNumber],
                maxLength: 30,
                decoration: const InputDecoration(labelText: 'Телефон', counterText: ''),
                onChanged: (_) => setState(() {}),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Показывать телефон участникам моих групп'),
                subtitle: const Text('Если выключено, номер видишь только ты'),
                value: _showPhone && _phone.text.trim().isNotEmpty,
                onChanged: _phone.text.trim().isEmpty ? null : (v) => setState(() => _showPhone = v),
              ),
              const SizedBox(height: 8),
              Text(
                'Участники твоих групп видят фото, имя, возраст, пол, профессию и увлечения. '
                'Email не видит никто.',
                style: t.bodySmall,
              ),
              const SizedBox(height: 16),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: _loading ? null : _save,
                child: const Text('Сохранить'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String? _ageHint() {
    final y = int.tryParse(_year.text.trim());
    if (y == null || _year.text.trim().length != 4) return null;
    final age = DateTime.now().year - y;
    if (age < 3 || age > 105) return null;
    return 'В группе будет видно: ${formatAge(age)}';
  }
}
