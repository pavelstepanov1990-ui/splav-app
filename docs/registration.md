# Регистрация: что настроить один раз

Вход в приложении сделан через Supabase Auth: email и пароль, Apple, Google.
Вход не обязателен: без аккаунта всё работает, как раньше.

Порядок: сначала Supabase и email (работает сразу), потом Google, потом Apple
(нужен платный аккаунт разработчика Apple, 99 $ в год).

## 1. Supabase и вход по email (10 минут)

Нужен проект Supabase из README («Как подключить сервер для групп»).

1. Supabase → проект → SQL Editor → New query → вставь весь файл
   `supabase/auth.sql` → Run. (Сначала должен быть выполнен `schema.sql`.)
2. Authentication → Sign In / Providers → Email: включено (по умолчанию так).
3. Там же «Confirm email»:
   - для тестов выключи: аккаунт создаётся сразу, без письма;
   - перед выходом в магазины включи обратно и подключи свою почту для писем
     (Authentication → Emails → SMTP Settings, например бесплатный Resend).
     Встроенная почта Supabase отправляет всего несколько писем в час.
4. Пришли в чат Project URL и publishable key (Project Settings → API), если
   ещё не прислал. Они же нужны для групп.

## 2. Вход через Google (20 минут)

1. Открой https://console.cloud.google.com, создай проект «Splav».
2. Google Auth Platform → Branding: название «Сплав», твой email → Save.
   Audience: External → Publish app.
3. Clients → Create client, три раза:
   - **Web application**, имя «Supabase». Authorized redirect URIs:
     `https://<твой-проект>.supabase.co/auth/v1/callback`.
     Скопируй **Client ID** и **Client secret**.
   - **iOS**, Bundle ID: `by.splav.splavApp` (или тот, что стоит у тебя в
     Xcode). Скопируй **Client ID**.
   - **Android**, Package name: `by.splav.splav_app`, SHA-1: на MacBook в
     папке проекта выполни
     `keytool -list -v -keystore ~/.android/debug.keystore -storepass android | grep SHA1`
     (для Google Play позже добавим второй SHA-1 из Play Console).
4. Supabase → Authentication → Sign In / Providers → Google → Enable:
   - Client IDs: Web Client ID и iOS Client ID через запятую (Web первым);
   - Client Secret: секрет от Web-клиента;
   - Skip nonce check: **включи** (так требует вход Google на iPhone);
   - Save.
5. Пришли в чат Web Client ID и iOS Client ID (секрет не присылай, он только
   для Supabase). Я впишу их в приложение, и кнопка Google появится.

## 3. Вход через Apple (после оплаты Apple Developer Program)

App Store требует кнопку Apple, если в приложении есть вход через Google.
С бесплатным Apple ID эта кнопка выдаёт понятную ошибку, остальное работает.

1. Оплати https://developer.apple.com/programs/ (99 $ в год).
2. developer.apple.com → Certificates, IDs & Profiles → Identifiers →
   App ID `by.splav.splavApp` (создай, если нет) → включи «Sign in with Apple» → Save.
3. Xcode → Runner → Signing & Capabilities → Team: твой платный аккаунт →
   «+ Capability» → Sign in with Apple. Xcode создаст файл
   `ios/Runner/Runner.entitlements`: его надо сохранить в репозиторий
   (или напиши мне, я добавлю).
4. Supabase → Authentication → Sign In / Providers → Apple → Enable →
   Client IDs: `by.splav.splavApp` → Save. Для входа на iPhone секретный ключ
   Apple не нужен.

## Как собрать с ключами

Ключи можно вписать в `lib/src/group_config.dart` и `lib/src/auth_config.dart`
или передать при сборке:

```
flutter run --release \
  --dart-define=SUPABASE_URL=https://xxxx.supabase.co \
  --dart-define=SUPABASE_KEY=sb_publishable_... \
  --dart-define=GOOGLE_WEB_CLIENT_ID=....apps.googleusercontent.com \
  --dart-define=GOOGLE_IOS_CLIENT_ID=....apps.googleusercontent.com
```

Для Google на iPhone ещё нужна строка в `ios/Runner/Info.plist`
(URL scheme = iOS Client ID задом наперёд, `com.googleusercontent.apps.…`):
её добавлю я, когда пришлёшь ID.

## Что где хранится

- Аккаунты: Supabase → Authentication → Users.
- Облачные маршруты: таблица `user_routes` (каждый видит только свои).
- Группы: `trip_groups.leader_user_id` и `trip_members.user_id` показывают,
  какой аккаунт за участником (пусто, если человек без входа).
- «Удалить аккаунт» в приложении удаляет пользователя и его облачные маршруты.
