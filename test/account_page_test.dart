import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/account_page.dart';
import 'package:splav_app/src/auth_api.dart';
import 'package:splav_app/src/auth_service.dart';
import 'package:splav_app/src/social_sign_in.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('sign in by email, then sign out', (tester) async {
    final api = AuthApi(
      url: 'https://x',
      key: 'k',
      client: MockClient(
        (req) async => http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'access_token': 'a',
              'refresh_token': 'r',
              'expires_in': 3600,
              'user': {
                'id': 'u',
                'email': 'pasha@example.com',
                'user_metadata': {'name': 'Паша'},
                'app_metadata': {'provider': 'email'},
              },
            }),
          ),
          200,
        ),
      ),
    );
    final auth = AuthService(api: api);
    var signedIn = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: AccountPage(
          auth: auth,
          social: SocialSignIn(api),
          onSignedIn: () async => signedIn++,
          syncNow: () async => null,
          lastSync: () => null,
          onSignedOut: () async {},
        ),
      ),
    );
    expect(find.text('Вход не обязателен'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Email'), 'pasha@example.com');
    await tester.enterText(find.widgetWithText(TextField, 'Пароль'), 'secret1');
    await tester.tap(find.widgetWithText(FilledButton, 'Войти'));
    await tester.pumpAndSettle();

    expect(auth.signedIn, isTrue);
    expect(signedIn, 1);
    expect(find.text('Паша'), findsOneWidget);
    expect(find.text('Выйти'), findsOneWidget);

    await tester.tap(find.text('Выйти'));
    await tester.pumpAndSettle();
    expect(auth.signedIn, isFalse);
    expect(find.textContaining('Маршруты остались на телефоне'), findsOneWidget);
  });

  testWidgets('a short password is caught before any request', (tester) async {
    final api = AuthApi(url: 'https://x', key: 'k', client: MockClient((_) async => fail('no request')));
    await tester.pumpWidget(
      MaterialApp(
        home: AccountPage(
          auth: AuthService(api: api),
          social: SocialSignIn(api),
          onSignedIn: () async {},
          syncNow: () async => null,
          lastSync: () => null,
          onSignedOut: () async {},
        ),
      ),
    );
    await tester.tap(find.text('Нет аккаунта? Создать'));
    await tester.pump();
    await tester.enterText(find.widgetWithText(TextField, 'Email'), 'a@b.c');
    await tester.enterText(find.widgetWithText(TextField, 'Пароль'), '123');
    await tester.tap(find.widgetWithText(FilledButton, 'Создать аккаунт'));
    await tester.pumpAndSettle();
    expect(find.text('Пароль: хотя бы 6 символов'), findsOneWidget);
  });
}
