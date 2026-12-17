import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'auth_api.dart';
import 'auth_service.dart';
import 'avatar.dart';
import 'profile.dart';
import 'profile_page.dart';
import 'social_sign_in.dart';

/// "Аккаунт": sign in or create an account, or see who is signed in.
class AccountPage extends StatefulWidget {
  AccountPage({
    super.key,
    required this.auth,
    required this.social,
    required this.onSignedIn,
    required this.syncNow,
    required this.lastSync,
    required this.onSignedOut,
    this.onOpenScratchMap,
    ProfileApi? profiles,
  }) : profiles = profiles ?? ProfileApi();

  /// Photo and "about me".
  final ProfileApi profiles;

  final AuthService auth;
  final SocialSignIn social;

  /// Called after any successful sign-in (to sync routes, name in groups).
  final Future<void> Function() onSignedIn;

  /// Syncs routes now. Returns an error text, or null when all went well.
  final Future<String?> Function() syncNow;
  final DateTime? Function() lastSync;
  final Future<void> Function() onSignedOut;

  /// Opens "Карта сплавов" (all rivers paddled).
  final VoidCallback? onOpenScratchMap;

  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _name = TextEditingController();
  bool _newAccount = false;
  bool _busy = false;
  String? _error;
  String? _info;
  Profile? _profile;

  @override
  void initState() {
    super.initState();
    _loadProfile();
  }

  Future<void> _loadProfile() async {
    final s = _auth.session;
    if (s == null) return;
    final cached = await widget.profiles.cached(s.userId);
    if (mounted && cached != null) setState(() => _profile = cached);
    try {
      final token = await _auth.accessToken();
      if (token == null) return;
      final p = await widget.profiles.load(token, s.userId);
      if (mounted) setState(() => _profile = p);
    } on Object {
      // Offline or no table yet: the profile screen explains.
    }
  }

  Future<void> _openProfile() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ProfilePage(
          auth: _auth,
          api: widget.profiles,
          onSaved: (p) async {
            if (mounted) setState(() => _profile = p);
            await widget.onSignedIn();
          },
        ),
      ),
    );
  }

  AuthService get _auth => widget.auth;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    try {
      await action();
    } on SignInCancelled {
      // The user closed the window.
    } on AuthException catch (e) {
      _error = e.message;
    } on Object catch (e) {
      _error = 'Не получилось: $e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _done(AuthSession s) async {
    await _auth.signedInWith(s);
    await widget.onSignedIn();
    unawaited(_loadProfile());
  }

  Future<void> _emailSubmit() => _run(() async {
    final email = _email.text.trim();
    final password = _password.text;
    if (!email.contains('@')) throw AuthException('Введи email');
    if (password.length < 6) throw AuthException('Пароль: хотя бы 6 символов');
    if (!_newAccount) {
      await _done(await _auth.api.signInWithEmail(email, password));
      return;
    }
    final result = await _auth.api.signUpWithEmail(email, password, name: _name.text);
    switch (result) {
      case SignedUp(:final session):
        await _done(session);
      case ConfirmEmail():
        _newAccount = false;
        _info =
            'Готово! Мы отправили письмо на $email. Открой его, нажми ссылку, '
            'потом вернись сюда и нажми «Войти».';
    }
  });

  Future<void> _forgotPassword() => _run(() async {
    final email = _email.text.trim();
    if (!email.contains('@')) throw AuthException('Сначала введи email');
    await _auth.api.sendPasswordReset(email);
    _info = 'Письмо со ссылкой для нового пароля отправлено на $email';
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _auth,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('Аккаунт')),
        body: SafeArea(
          child: AbsorbPointer(
            absorbing: _busy,
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                if (_busy) const LinearProgressIndicator(),
                if (_error != null) _note(_error!, Colors.red.shade50, Colors.red.shade900),
                if (_info != null) _note(_info!, Colors.green.shade50, Colors.green.shade900),
                ...(_auth.signedIn ? _signedIn(context) : _signIn(context)),
              ],
            ),
          ),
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

  List<Widget> _signIn(BuildContext context) {
    final theme = Theme.of(context);
    return [
      Text('Вход не обязателен', style: theme.textTheme.titleLarge),
      const SizedBox(height: 4),
      const Text(
        'Карта, маршруты и навигатор работают и без аккаунта. '
        'С аккаунтом маршруты сохраняются в облаке и появятся на новом телефоне, '
        'а группы привязаны к тебе, а не к телефону.',
      ),
      if (!_auth.isConfigured) ...[
        const SizedBox(height: 12),
        _note('Сервер для входа ещё не подключён в этой сборке.', Colors.orange.shade50, Colors.orange.shade900),
      ],
      const SizedBox(height: 20),
      if (widget.social.appleAvailable)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: Colors.black,
              foregroundColor: Colors.white,
              minimumSize: const Size.fromHeight(48),
            ),
            icon: const Icon(Icons.apple),
            label: const Text('Войти через Apple'),
            onPressed: () => _run(() async => _done(await widget.social.apple())),
          ),
        ),
      if (widget.social.googleAvailable)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
            icon: const Text('G', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            label: const Text('Войти через Google'),
            onPressed: () => _run(() async => _done(await widget.social.google())),
          ),
        ),
      const SizedBox(height: 12),
      Text(_newAccount ? 'Новый аккаунт по email' : 'Вход по email', style: theme.textTheme.titleMedium),
      if (_newAccount)
        TextField(
          controller: _name,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(labelText: 'Имя (так тебя увидят в группе)'),
        ),
      TextField(
        controller: _email,
        keyboardType: TextInputType.emailAddress,
        autocorrect: false,
        autofillHints: const [AutofillHints.email],
        decoration: const InputDecoration(labelText: 'Email'),
      ),
      TextField(
        controller: _password,
        obscureText: true,
        autofillHints: [_newAccount ? AutofillHints.newPassword : AutofillHints.password],
        decoration: const InputDecoration(labelText: 'Пароль'),
        onSubmitted: (_) => _emailSubmit(),
      ),
      const SizedBox(height: 12),
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        onPressed: _emailSubmit,
        child: Text(_newAccount ? 'Создать аккаунт' : 'Войти'),
      ),
      TextButton(
        onPressed: () => setState(() {
          _newAccount = !_newAccount;
          _error = null;
          _info = null;
        }),
        child: Text(_newAccount ? 'Уже есть аккаунт? Войти' : 'Нет аккаунта? Создать'),
      ),
      if (!_newAccount) TextButton(onPressed: _forgotPassword, child: const Text('Забыл пароль')),
    ];
  }

  List<Widget> _signedIn(BuildContext context) {
    final s = _auth.session!;
    final theme = Theme.of(context);
    final last = widget.lastSync();
    final via = switch (s.provider) {
      'apple' => 'через Apple',
      'google' => 'через Google',
      _ => 'по email',
    };
    return [
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: UserAvatar(
          url: _profile?.avatarPath == null ? null : widget.profiles.urlOf(_profile!.avatarPath!),
          name: _profile?.name ?? s.label,
          radius: 24,
        ),
        title: Text(_profile?.name ?? s.label, style: theme.textTheme.titleLarge),
        subtitle: Text([if (s.email != null && s.email != s.label) s.email!, 'вход $via'].join(' · ')),
        trailing: const Icon(Icons.chevron_right),
        onTap: _openProfile,
      ),
      OutlinedButton.icon(
        icon: const Icon(Icons.badge_outlined),
        label: const Text('Профиль: фото и о себе'),
        onPressed: _openProfile,
      ),
      if (widget.onOpenScratchMap != null)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.map_outlined),
          title: const Text('Карта сплавов'),
          subtitle: const Text('Все реки, где ты прошёл, за все годы'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {
            Navigator.of(context).pop();
            widget.onOpenScratchMap!();
          },
        ),
      const Divider(),
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.cloud_done_outlined),
        title: const Text('Мои маршруты в облаке'),
        subtitle: Text(
          last == null
              ? 'Ещё не синхронизировались'
              : 'Синхронизировано в ${last.hour.toString().padLeft(2, '0')}:'
                    '${last.minute.toString().padLeft(2, '0')}',
        ),
        trailing: TextButton(
          onPressed: () => _run(() async {
            final err = await widget.syncNow();
            if (err != null) throw AuthException(err);
            _info = 'Маршруты синхронизированы';
          }),
          child: const Text('Обновить'),
        ),
      ),
      const SizedBox(height: 24),
      OutlinedButton.icon(
        icon: const Icon(Icons.logout),
        label: const Text('Выйти'),
        onPressed: () => _run(() async {
          await widget.social.signOut();
          await _auth.signOut();
          await widget.profiles.forget();
          _profile = null;
          await widget.onSignedOut();
          _info = 'Ты вышел. Маршруты остались на телефоне.';
        }),
      ),
      const SizedBox(height: 8),
      TextButton(
        style: TextButton.styleFrom(foregroundColor: Colors.red.shade700),
        onPressed: _confirmDelete,
        child: const Text('Удалить аккаунт'),
      ),
    ];
  }

  Future<void> _confirmDelete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Удалить аккаунт?'),
        content: const Text(
          'Аккаунт, профиль с фото и маршруты в облаке удалятся навсегда. '
          'Маршруты на этом телефоне останутся.',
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
    if (ok != true) return;
    await _run(() async {
      final photo = _profile?.avatarPath;
      final token = await _auth.accessToken();
      if (photo != null && token != null) await widget.profiles.deleteAvatar(token, photo);
      await _auth.deleteAccount();
      await widget.profiles.forget();
      _profile = null;
      await widget.social.signOut();
      await widget.onSignedOut();
      _info = 'Аккаунт удалён';
    });
  }
}
