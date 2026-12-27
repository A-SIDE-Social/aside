import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_colors.dart';
import '../../core/config/env.dart';
import '../../providers/auth_provider.dart';
import 'account_code.dart';

enum _Step { start, currentCode, newEmail, newCode }

/// Changes the sign-in email. The current address stays in use until the new
/// one is confirmed, so leaving early changes nothing.
class ChangeEmailScreen extends ConsumerStatefulWidget {
  const ChangeEmailScreen({super.key});

  @override
  ConsumerState<ChangeEmailScreen> createState() => _ChangeEmailScreenState();
}

class _ChangeEmailScreenState extends ConsumerState<ChangeEmailScreen> {
  final _code = TextEditingController();
  final _email = TextEditingController();
  var _step = _Step.start;
  String? _ticket;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _code.dispose();
    _email.dispose();
    super.dispose();
  }

  bool get _ready => switch (_step) {
        _Step.start => true,
        _Step.currentCode || _Step.newCode => _code.text.length == 6,
        _Step.newEmail => _email.text.trim().contains('@'),
      };

  void _goTo(_Step step) {
    _code.clear();
    _step = step;
  }

  Future<void> _submit() async {
    if (_busy || !_ready) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final auth = ref.read(authProvider.notifier);
    final email = _email.text.trim().toLowerCase();
    try {
      switch (_step) {
        case _Step.start:
          await auth.startEmailChange();
          if (mounted) setState(() => _goTo(_Step.currentCode));
        case _Step.currentCode:
          final ticket = await auth.verifyEmailChange(_code.text);
          if (!mounted) return;
          setState(() {
            _ticket = ticket;
            _goTo(_Step.newEmail);
          });
        case _Step.newEmail:
          if (email == ref.read(authProvider).user?.email?.toLowerCase()) {
            setState(() => _error = 'That’s already your sign-in email.');
            return;
          }
          await auth.sendNewEmailCode(ticket: _ticket!, email: email);
          if (mounted) setState(() => _goTo(_Step.newCode));
        case _Step.newCode:
          await auth.confirmEmailChange(
              ticket: _ticket!, email: email, code: _code.text);
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('You now sign in with $email')));
          Navigator.of(context).pop(true);
      }
    } catch (error) {
      if (!mounted) return;
      final data = error is DioException ? error.response?.data : null;
      setState(() {
        _error = accountChangeError(error);
        if (data is Map && data['code'] == 'email_change_restart') {
          _ticket = null;
          _goTo(_Step.start);
        }
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodyMedium
        ?.copyWith(color: AppColors.of(context).textSecondary);
    final current = ref.watch(authProvider).user?.email;
    final next = _email.text.trim().toLowerCase();

    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('Sign-in email')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              ...switch (_step) {
                _Step.start => [
                    Text(current ?? 'No email on this account',
                        style: theme.textTheme.titleMedium),
                    const SizedBox(height: 12),
                    Text(
                        'To change it, we’ll first email a code to this '
                        'address, then one to the new address. You stay signed '
                        'in, and your posts and messages stay the same.',
                        style: secondary),
                    const SizedBox(height: 12),
                    Text(
                        'Can’t open that inbox anymore? Contact '
                        '${Env.supportEmail}.',
                        style: secondary),
                  ],
                _Step.currentCode => [
                    Text('Enter the code we sent to $current.',
                        style: secondary),
                    const SizedBox(height: 16),
                    _codeField(),
                  ],
                _Step.newEmail => [
                    Text('What’s your new email?', style: secondary),
                    const SizedBox(height: 16),
                    TextField(
                      key: const Key('new-email-field'),
                      controller: _email,
                      enabled: !_busy,
                      autofocus: true,
                      autocorrect: false,
                      keyboardType: TextInputType.emailAddress,
                      autofillHints: const [AutofillHints.email],
                      decoration: const InputDecoration(labelText: 'New email'),
                      onChanged: (_) => setState(() {}),
                      onSubmitted: (_) => _submit(),
                    ),
                  ],
                _Step.newCode => [
                    Text('Enter the code we sent to $next.', style: secondary),
                    const SizedBox(height: 16),
                    _codeField(),
                    const SizedBox(height: 12),
                    Text(
                        'No code? Check the address and your spam folder. An '
                        'email that already has an A/SIDE account can’t be '
                        'used.',
                        style: secondary),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: _busy
                            ? null
                            : () => setState(() {
                                  _error = null;
                                  _goTo(_Step.newEmail);
                                }),
                        child: const Text('Use a different email'),
                      ),
                    ),
                  ],
              },
              if (_error != null) ...[
                const SizedBox(height: 16),
                Semantics(
                  liveRegion: true,
                  child: Text(_error!,
                      style: const TextStyle(color: AppColors.error)),
                ),
              ],
              const SizedBox(height: 24),
              FilledButton(
                onPressed: _busy || !_ready || current == null ? null : _submit,
                child: Text(_busy
                    ? 'Please wait…'
                    : switch (_step) {
                        _Step.start => 'Email me a code',
                        _Step.currentCode => 'Continue',
                        _Step.newEmail => 'Send code',
                        _Step.newCode => 'Change email',
                      }),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _codeField() => AccountCodeField(
      key: ValueKey(_step),
      controller: _code,
      enabled: !_busy,
      onChanged: (_) => setState(() {}));
}
