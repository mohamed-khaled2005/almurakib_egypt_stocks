import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../providers/app_manager_provider.dart';
import '../widgets/chevron_right_icon.dart';

enum _ResetStep { email, verifyCode, password }

class ForgotPasswordScreen extends StatefulWidget {
  final String? initialEmail;

  const ForgotPasswordScreen({super.key, this.initialEmail});

  @override
  State<ForgotPasswordScreen> createState() => _ForgotPasswordScreenState();
}

class _ForgotPasswordScreenState extends State<ForgotPasswordScreen> {
  late final TextEditingController _emailController;
  final TextEditingController _codeController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _confirmPasswordController =
      TextEditingController();

  _ResetStep _step = _ResetStep.email;
  String _resetToken = '';
  bool _obscurePassword = true;
  bool _obscureConfirmPassword = true;
  bool _submitting = false;
  String? _errorMessage;
  String? _infoMessage;
  int _resendCooldownSeconds = 0;
  Timer? _resendTimer;

  @override
  void initState() {
    super.initState();
    _emailController = TextEditingController(text: widget.initialEmail ?? '');
  }

  @override
  void dispose() {
    _resendTimer?.cancel();
    _emailController.dispose();
    _codeController.dispose();
    _passwordController.dispose();
    _confirmPasswordController.dispose();
    super.dispose();
  }

  void _startResendCooldown() {
    _resendTimer?.cancel();
    setState(() {
      _resendCooldownSeconds = 60;
    });
    _resendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_resendCooldownSeconds <= 1) {
        timer.cancel();
        setState(() {
          _resendCooldownSeconds = 0;
        });
      } else {
        setState(() {
          _resendCooldownSeconds--;
        });
      }
    });
  }

  void _handleBack() {
    if (_submitting) return;
    if (_step == _ResetStep.password) {
      setState(() {
        _step = _ResetStep.verifyCode;
        _errorMessage = null;
        _infoMessage = null;
      });
    } else if (_step == _ResetStep.verifyCode) {
      setState(() {
        _step = _ResetStep.email;
        _resetToken = '';
        _codeController.clear();
        _errorMessage = null;
        _infoMessage = null;
      });
    } else {
      Navigator.pop(context);
    }
  }

  Future<void> _submitEmail() async {
    final email = _emailController.text.trim();
    if (email.isEmpty) {
      setState(() {
        _errorMessage = 'يرجى إدخال البريد الإلكتروني.';
        _infoMessage = null;
      });
      return;
    }

    if (!RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(email)) {
      setState(() {
        _errorMessage = 'يرجى إدخال بريد إلكتروني صحيح.';
        _infoMessage = null;
      });
      return;
    }

    setState(() {
      _submitting = true;
      _errorMessage = null;
      _infoMessage = null;
    });

    final manager = context.read<AppManagerProvider>();
    try {
      final ok = await manager.requestPasswordReset(email);
      if (!mounted) return;

      if (ok) {
        _codeController.clear();
        _resetToken = '';
        _startResendCooldown();
        setState(() {
          _step = _ResetStep.verifyCode;
          _errorMessage = null;
          _infoMessage =
              'تم إرسال رمز التحقق المكوّن من 6 أرقام إلى بريدك الإلكتروني.';
        });
      } else {
        setState(() {
          _errorMessage = manager.errorMessage ??
              'تعذر إرسال رمز التحقق الآن. يرجى المحاولة بعد قليل.';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _errorMessage = 'تعذر إرسال رمز التحقق الآن. يرجى المحاولة بعد قليل.';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  Future<void> _resendCode() async {
    if (_submitting || _resendCooldownSeconds > 0) return;

    final email = _emailController.text.trim();
    if (email.isEmpty) {
      setState(() {
        _step = _ResetStep.email;
        _errorMessage = 'يرجى إدخال البريد الإلكتروني.';
      });
      return;
    }

    setState(() {
      _submitting = true;
      _errorMessage = null;
      _infoMessage = null;
    });

    final manager = context.read<AppManagerProvider>();
    try {
      final ok = await manager.requestPasswordReset(email);
      if (!mounted) return;

      if (ok) {
        _codeController.clear();
        _resetToken = '';
        _startResendCooldown();
        setState(() {
          _infoMessage = 'تم إرسال رمز تحقق جديد إلى بريدك الإلكتروني.';
        });
      } else {
        setState(() {
          _errorMessage = manager.errorMessage ??
              'تعذر إعادة إرسال رمز التحقق الآن. يرجى المحاولة لاحقاً.';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _errorMessage =
              'تعذر إعادة إرسال رمز التحقق الآن. يرجى المحاولة لاحقاً.';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  Future<void> _submitVerifyCode() async {
    final code = _codeController.text.trim();
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() {
        _errorMessage = 'يرجى إدخال رمز التحقق المكوّن من 6 أرقام.';
        _infoMessage = null;
      });
      return;
    }

    setState(() {
      _submitting = true;
      _errorMessage = null;
      _infoMessage = null;
    });

    final manager = context.read<AppManagerProvider>();
    try {
      final token = await manager.verifyPasswordResetCode(
        identifier: _emailController.text.trim(),
        code: code,
      );
      if (!mounted) return;

      if (token != null && token.trim().isNotEmpty) {
        _passwordController.clear();
        _confirmPasswordController.clear();
        setState(() {
          _resetToken = token.trim();
          _step = _ResetStep.password;
          _errorMessage = null;
          _infoMessage = null;
        });
      } else {
        setState(() {
          _resetToken = '';
          _errorMessage = manager.errorMessage ??
              'رمز التحقق غير صحيح أو منتهي الصلاحية.';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _resetToken = '';
          _errorMessage = 'تعذر التحقق من الرمز الآن. يرجى المحاولة لاحقاً.';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  Future<void> _submitNewPassword() async {
    if (_resetToken.trim().isEmpty) {
      setState(() {
        _step = _ResetStep.verifyCode;
        _errorMessage =
            'يرجى إدخال رمز التحقق المرسل إلى بريدك الإلكتروني أولاً.';
        _infoMessage = null;
      });
      return;
    }

    final password = _passwordController.text;
    final confirm = _confirmPasswordController.text;

    if (password.length < 8) {
      setState(() {
        _errorMessage = 'كلمة المرور يجب أن تكون 8 أحرف على الأقل.';
      });
      return;
    }

    if (password != confirm) {
      setState(() {
        _errorMessage = 'كلمتا المرور غير متطابقتين.';
      });
      return;
    }

    setState(() {
      _submitting = true;
      _errorMessage = null;
    });

    final manager = context.read<AppManagerProvider>();
    try {
      final ok = await manager.resetPassword(
        identifier: _emailController.text.trim(),
        resetToken: _resetToken,
        password: password,
      );

      if (!mounted) return;

      if (ok) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'تم تحديث كلمة المرور بنجاح. يمكنك تسجيل الدخول الآن.',
              style: TextStyle(fontFamily: 'Tajawal', fontWeight: FontWeight.w700),
              textAlign: TextAlign.center,
            ),
            backgroundColor: Color(0xFF16A34A),
          ),
        );
        Navigator.pop(context);
      } else {
        setState(() {
          _errorMessage = manager.errorMessage ??
              'تعذر حفظ كلمة المرور. يرجى المحاولة لاحقاً.';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _errorMessage = 'تعذر حفظ كلمة المرور. يرجى المحاولة لاحقاً.';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _step == _ResetStep.email,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _handleBack();
        }
      },
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: Colors.white,
          body: SafeArea(
            child: Column(
              children: [
                // 1. Top bar with Back Chevron
                Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8, top: 4),
                    child: IconButton(
                      onPressed: _handleBack,
                      icon: const ChevronRightIcon(
                        size: 20,
                        color: Color(0xFF374151),
                      ),
                    ),
                  ),
                ),

                // 2. Scrollable Content
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: switch (_step) {
                      _ResetStep.email => _buildForgotPasswordStep(),
                      _ResetStep.verifyCode => _buildVerifyCodeStep(),
                      _ResetStep.password => _buildNewPasswordStep(),
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeaderLogo() {
    return Image.asset(
      'assets/images/Icon.png',
      width: 115,
      height: 115,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => Container(
        width: 100,
        height: 100,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          color: Color(0xFFC1121F),
        ),
        child: const Icon(
          Icons.assessment_rounded,
          size: 50,
          color: Colors.white,
        ),
      ),
    );
  }

  Widget _buildBanners() {
    return Column(
      children: [
        if (_infoMessage != null) ...[
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: const Color(0xFFDCFCE7),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              textDirection: TextDirection.rtl,
              children: [
                const Icon(
                  Icons.mark_email_read_outlined,
                  color: Color(0xFF15803D),
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _infoMessage!,
                    style: const TextStyle(
                      fontFamily: 'Tajawal',
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF166534),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (_errorMessage != null) ...[
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: const Color(0xFFFEE2E2),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              textDirection: TextDirection.rtl,
              children: [
                const Icon(
                  Icons.error_outline_rounded,
                  color: Color(0xFFDC2626),
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _errorMessage!,
                    style: const TextStyle(
                      fontFamily: 'Tajawal',
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF991B1B),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildPrimaryButton({
    required String label,
    required VoidCallback? onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: double.infinity,
        height: 48,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: const Color(0xFFDC2626),
          borderRadius: BorderRadius.circular(10),
        ),
        child: _submitting
            ? const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(
                  color: Colors.white,
                  strokeWidth: 2.2,
                ),
              )
            : Text(
                label,
                style: const TextStyle(
                  fontFamily: 'Tajawal',
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                ),
              ),
      ),
    );
  }

  // ==========================================
  // STEP 1: FORGOT PASSWORD (EMAIL)
  // ==========================================

  Widget _buildForgotPasswordStep() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SizedBox(height: 8),
        _buildHeaderLogo(),
        const SizedBox(height: 20),
        const Text(
          'نسيت كلمة المرور؟',
          style: TextStyle(
            fontFamily: 'Tajawal',
            fontSize: 22,
            fontWeight: FontWeight.w900,
            color: Color(0xFF111827),
          ),
        ),
        const SizedBox(height: 6),
        const Text(
          'اكتب بريدك الإلكتروني وسنرسل لك رمز تحقق مكوّناً من 6 أرقام\nلتعيين كلمة مرور جديدة.',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: 'Tajawal',
            fontSize: 14,
            fontWeight: FontWeight.w500,
            color: Color(0xFF4B5563),
            height: 1.45,
          ),
        ),
        _buildBanners(),
        const SizedBox(height: 28),
        _buildFieldLabel('البريد الإلكتروني'),
        const SizedBox(height: 8),
        Container(
          height: 48,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: const Color(0xFFE5E7EB)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          child: TextField(
            key: const Key('forgot_email_field'),
            controller: _emailController,
            keyboardType: TextInputType.emailAddress,
            textDirection: TextDirection.ltr,
            textAlign: TextAlign.right,
            cursorColor: const Color(0xFFDC2626),
            onSubmitted: (_) => _submitting ? null : _submitEmail(),
            style: const TextStyle(
              fontFamily: 'Tajawal',
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Color(0xFF1E293B),
            ),
            decoration: const InputDecoration(
              isDense: true,
              hintText: 'name@gmail.com',
              hintTextDirection: TextDirection.ltr,
              hintStyle: TextStyle(
                fontFamily: 'Tajawal',
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: Color(0xFF94A3B8),
              ),
              border: InputBorder.none,
              contentPadding: EdgeInsets.zero,
            ),
          ),
        ),
        const SizedBox(height: 28),
        _buildPrimaryButton(
          label: 'إرسال رمز التحقق',
          onTap: _submitting ? null : _submitEmail,
        ),
        const SizedBox(height: 20),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          textDirection: TextDirection.rtl,
          children: [
            const Text(
              'تذكرتها؟ ',
              style: TextStyle(
                fontFamily: 'Tajawal',
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: Color(0xFF4B5563),
              ),
            ),
            InkWell(
              onTap: () => Navigator.pop(context),
              child: const Text(
                'تسجيل الدخول',
                style: TextStyle(
                  fontFamily: 'Tajawal',
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFFDC2626),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  // ==========================================
  // STEP 2: VERIFY 6-DIGIT EMAIL CODE
  // ==========================================

  Widget _buildVerifyCodeStep() {
    final targetEmail = _emailController.text.trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SizedBox(height: 8),
        _buildHeaderLogo(),
        const SizedBox(height: 20),
        const Text(
          'أدخل رمز التحقق',
          style: TextStyle(
            fontFamily: 'Tajawal',
            fontSize: 22,
            fontWeight: FontWeight.w900,
            color: Color(0xFF111827),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'أرسلنا رمز تحقق مكوّناً من 6 أرقام إلى\n$targetEmail',
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontFamily: 'Tajawal',
            fontSize: 14,
            fontWeight: FontWeight.w500,
            color: Color(0xFF4B5563),
            height: 1.5,
          ),
        ),
        _buildBanners(),
        const SizedBox(height: 26),
        _buildFieldLabel('رمز التحقق (6 أرقام)'),
        const SizedBox(height: 8),
        Container(
          height: 54,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: const Color(0xFFE5E7EB)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          child: TextField(
            key: const Key('forgot_code_field'),
            controller: _codeController,
            keyboardType: TextInputType.number,
            textDirection: TextDirection.ltr,
            textAlign: TextAlign.center,
            autofillHints: const [AutofillHints.oneTimeCode],
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(6),
            ],
            cursorColor: const Color(0xFFDC2626),
            onSubmitted: (_) => _submitting ? null : _submitVerifyCode(),
            style: const TextStyle(
              fontFamily: 'Tajawal',
              fontSize: 22,
              fontWeight: FontWeight.w800,
              letterSpacing: 8,
              color: Color(0xFF111827),
            ),
            decoration: const InputDecoration(
              isDense: true,
              hintText: '• • • • • •',
              hintTextDirection: TextDirection.ltr,
              hintStyle: TextStyle(
                fontFamily: 'Tajawal',
                fontSize: 18,
                fontWeight: FontWeight.w600,
                letterSpacing: 4,
                color: Color(0xFF94A3B8),
              ),
              border: InputBorder.none,
              contentPadding: EdgeInsets.zero,
            ),
          ),
        ),
        const SizedBox(height: 24),
        _buildPrimaryButton(
          label: 'تحقق من الرمز',
          onTap: _submitting ? null : _submitVerifyCode,
        ),
        const SizedBox(height: 16),
        if (_resendCooldownSeconds > 0)
          Text(
            'يمكنك إعادة إرسال الرمز بعد $_resendCooldownSeconds ثانية',
            style: const TextStyle(
              fontFamily: 'Tajawal',
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: Color(0xFF64748B),
            ),
          )
        else
          TextButton(
            onPressed: _submitting ? null : _resendCode,
            child: const Text(
              'إعادة إرسال رمز التحقق',
              style: TextStyle(
                fontFamily: 'Tajawal',
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: Color(0xFFDC2626),
              ),
            ),
          ),
        TextButton(
          onPressed: _submitting
              ? null
              : () {
                  setState(() {
                    _step = _ResetStep.email;
                    _resetToken = '';
                    _codeController.clear();
                    _errorMessage = null;
                    _infoMessage = null;
                  });
                },
          child: const Text(
            'تغيير البريد الإلكتروني',
            style: TextStyle(
              fontFamily: 'Tajawal',
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: Color(0xFF4B5563),
            ),
          ),
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  // ==========================================
  // STEP 3: NEW PASSWORD
  // ==========================================

  Widget _buildNewPasswordStep() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SizedBox(height: 8),
        _buildHeaderLogo(),
        const SizedBox(height: 20),
        const Text(
          'كلمة مرور جديدة',
          style: TextStyle(
            fontFamily: 'Tajawal',
            fontSize: 22,
            fontWeight: FontWeight.w900,
            color: Color(0xFF111827),
          ),
        ),
        const SizedBox(height: 6),
        const Text(
          'اختر كلمة مرور جديدة لحسابك',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: 'Tajawal',
            fontSize: 14,
            fontWeight: FontWeight.w500,
            color: Color(0xFF4B5563),
          ),
        ),
        _buildBanners(),
        const SizedBox(height: 24),
        _buildFieldLabel('كلمة المرور الجديدة'),
        const SizedBox(height: 8),
        _buildPasswordInput(
          fieldKey: const Key('forgot_new_password_field'),
          controller: _passwordController,
          obscureText: _obscurePassword,
          onToggle: () => setState(() => _obscurePassword = !_obscurePassword),
          hintText: 'ادخل كلمة مرور',
        ),
        const SizedBox(height: 6),
        const Align(
          alignment: Alignment.centerRight,
          child: Text(
            'استخدم 8 أحرف على الأقل.',
            style: TextStyle(
              fontFamily: 'Tajawal',
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: Color(0xFF64748B),
            ),
          ),
        ),
        const SizedBox(height: 16),
        _buildFieldLabel('تأكيد كلمة المرور'),
        const SizedBox(height: 8),
        _buildPasswordInput(
          fieldKey: const Key('forgot_confirm_password_field'),
          controller: _confirmPasswordController,
          obscureText: _obscureConfirmPassword,
          onToggle: () => setState(
            () => _obscureConfirmPassword = !_obscureConfirmPassword,
          ),
          hintText: 'ادخل كلمة مرور',
        ),
        const SizedBox(height: 28),
        _buildPrimaryButton(
          label: 'حفظ كلمة المرور',
          onTap: _submitting ? null : _submitNewPassword,
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  Widget _buildFieldLabel(String label) {
    return Align(
      alignment: Alignment.centerRight,
      child: Text(
        label,
        style: const TextStyle(
          fontFamily: 'Tajawal',
          fontSize: 14,
          fontWeight: FontWeight.w700,
          color: Color(0xFF1E293B),
        ),
      ),
    );
  }

  Widget _buildPasswordInput({
    Key? fieldKey,
    required TextEditingController controller,
    required bool obscureText,
    required VoidCallback onToggle,
    required String hintText,
  }) {
    return Container(
      height: 48,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE5E7EB)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14),
      alignment: Alignment.center,
      child: Row(
        textDirection: TextDirection.rtl,
        children: [
          Expanded(
            child: TextField(
              key: fieldKey,
              controller: controller,
              obscureText: obscureText,
              textDirection: TextDirection.rtl,
              textAlign: TextAlign.right,
              cursorColor: const Color(0xFFDC2626),
              style: const TextStyle(
                fontFamily: 'Tajawal',
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: Color(0xFF1E293B),
              ),
              decoration: InputDecoration(
                isDense: true,
                hintText: hintText,
                hintTextDirection: TextDirection.rtl,
                hintStyle: const TextStyle(
                  fontFamily: 'Tajawal',
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  color: Color(0xFF94A3B8),
                ),
                border: InputBorder.none,
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(
                obscureText
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
                color: const Color(0xFF94A3B8),
                size: 20,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
