import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:egyptian_stock_monitor/providers/app_manager_provider.dart';
import 'package:egyptian_stock_monitor/screens/forgot_password_screen.dart';
import 'package:egyptian_stock_monitor/services/app_manager_api_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  Widget buildTestableScreen(AppManagerProvider provider) {
    return ChangeNotifierProvider<AppManagerProvider>.value(
      value: provider,
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => const ForgotPasswordScreen(),
                    ),
                  );
                },
                child: const Text('فتح'),
              ),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets(
      'ForgotPasswordScreen enforces 3-step SMTP OTP flow and forwards verified 64-char reset_token',
      (WidgetTester tester) async {
    const validResetToken =
        '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
    final requests = <(String path, Map<String, dynamic> body)>[];

    http.Response jsonResponse(Map<String, dynamic> body, int status) {
      return http.Response(
        jsonEncode(body),
        status,
        headers: const <String, String>{
          'content-type': 'application/json; charset=utf-8',
        },
      );
    }

    final mockClient = MockClient((request) async {
      final payload =
          jsonDecode(request.body) as Map<String, dynamic>? ?? <String, dynamic>{};
      requests.add((request.url.path, payload));

      if (request.url.path.endsWith('/auth/password/forgot')) {
        if (payload['email'] == 'missing@almurakib.com') {
          return jsonResponse(<String, dynamic>{
            'message': 'البريد الإلكتروني المدخل غير مسجل لدينا في النظام.',
            'code': 'email_not_found',
          }, 422);
        }
        return jsonResponse(<String, dynamic>{
          'message': 'تم إرسال رمز التحقق إلى بريدك الإلكتروني بنجاح.',
          'identifier': 'email',
          'expires_in': 600,
        }, 200);
      }

      if (request.url.path.endsWith('/auth/password/verify')) {
        if (payload['code'] != '654321') {
          return jsonResponse(<String, dynamic>{
            'message': 'رمز التحقق غير صحيح.',
            'code': 'password_reset_code_invalid',
          }, 422);
        }
        return jsonResponse(<String, dynamic>{
          'message': 'تم التحقق من الرمز بنجاح.',
          'reset_token': validResetToken,
          'expires_in': 600,
        }, 200);
      }

      if (request.url.path.endsWith('/auth/password/reset')) {
        if (payload['reset_token'] != validResetToken) {
          return jsonResponse(<String, dynamic>{
            'message': 'رمز الجلسة غير صالح.',
          }, 422);
        }
        return jsonResponse(<String, dynamic>{
          'message': 'تم تغيير كلمة المرور بنجاح. يمكنك تسجيل الدخول الآن.',
        }, 200);
      }

      return jsonResponse(<String, dynamic>{}, 404);
    });

    final provider = AppManagerProvider(
      api: AppManagerApiService(client: mockClient),
    );

    await tester.pumpWidget(buildTestableScreen(provider));
    await tester.tap(find.text('فتح'));
    await tester.pumpAndSettle();

    // Step 1: rejected unregistered email must stay on email step (never jump to password).
    await tester.enterText(
      find.byKey(const Key('forgot_email_field')),
      'missing@almurakib.com',
    );
    await tester.tap(find.text('إرسال رمز التحقق'));
    await tester.pumpAndSettle();

    expect(
      find.text('البريد الإلكتروني المدخل غير مسجل لدينا في النظام.'),
      findsOneWidget,
    );
    expect(find.text('أدخل رمز التحقق'), findsNothing);
    expect(find.text('كلمة مرور جديدة'), findsNothing);

    // Step 1: registered email transitions to OTP code verification screen (NOT password screen!).
    await tester.enterText(
      find.byKey(const Key('forgot_email_field')),
      'user@almurakib.com',
    );
    await tester.tap(find.text('إرسال رمز التحقق'));
    await tester.pumpAndSettle();

    expect(find.text('أدخل رمز التحقق'), findsOneWidget);
    expect(find.text('كلمة مرور جديدة'), findsNothing);

    // Step 2: wrong OTP code stays on OTP screen.
    await tester.enterText(
      find.byKey(const Key('forgot_code_field')),
      '111111',
    );
    await tester.tap(find.text('تحقق من الرمز'));
    await tester.pumpAndSettle();

    expect(find.text('رمز التحقق غير صحيح.'), findsOneWidget);
    expect(find.text('أدخل رمز التحقق'), findsOneWidget);
    expect(find.text('كلمة مرور جديدة'), findsNothing);

    // Step 2: valid 6-digit OTP unlocks new password step.
    await tester.enterText(
      find.byKey(const Key('forgot_code_field')),
      '654321',
    );
    await tester.tap(find.text('تحقق من الرمز'));
    await tester.pumpAndSettle();

    expect(find.text('كلمة مرور جديدة'), findsOneWidget);

    // Step 3: mismatching passwords validated locally before calling reset endpoint.
    await tester.enterText(
      find.byKey(const Key('forgot_new_password_field')),
      'NewPass1234',
    );
    await tester.enterText(
      find.byKey(const Key('forgot_confirm_password_field')),
      'Mismatch123',
    );
    await tester.tap(find.text('حفظ كلمة المرور'));
    await tester.pumpAndSettle();

    expect(find.text('كلمتا المرور غير متطابقتين.'), findsOneWidget);

    // Step 3: matching password posts exact 64-char verified reset_token and completes flow.
    await tester.enterText(
      find.byKey(const Key('forgot_confirm_password_field')),
      'NewPass1234',
    );
    await tester.tap(find.text('حفظ كلمة المرور'));
    await tester.pumpAndSettle();

    final resetCall = requests.lastWhere(
      (entry) => entry.$1.endsWith('/auth/password/reset'),
    );
    expect(resetCall.$2['email'], 'user@almurakib.com');
    expect(resetCall.$2['reset_token'], validResetToken);
    expect(resetCall.$2['password'], 'NewPass1234');
    expect(resetCall.$2['target_app_slug'], 'almurakib_egypt_stocks');

    expect(
      find.text('تم تحديث كلمة المرور بنجاح. يمكنك تسجيل الدخول الآن.'),
      findsOneWidget,
    );
    expect(find.text('فتح'), findsOneWidget);

    // Clean up resend countdown timer if active before disposal.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
