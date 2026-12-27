import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_colors.dart';
import '../../core/config/constants.dart';
import '../../core/services/revenuecat_service.dart';
import '../../providers/auth_provider.dart';
import 'account_code.dart';

/// Permanently deletes the account after an emailed code.
class DeleteAccountScreen extends ConsumerStatefulWidget {
  const DeleteAccountScreen({super.key});

  @override
  ConsumerState<DeleteAccountScreen> createState() =>
      _DeleteAccountScreenState();
}

class _DeleteAccountScreenState extends ConsumerState<DeleteAccountScreen> {
  final _code = TextEditingController();
  bool _sent = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final auth = ref.read(authProvider.notifier);
    try {
      if (_sent) {
        // Signing out takes this screen away.
        await auth.deleteAccount(_code.text);
      } else {
        await auth.requestAccountDeletion();
        if (mounted) setState(() => _sent = true);
      }
    } catch (error) {
      if (mounted) setState(() => _error = accountChangeError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodyMedium
        ?.copyWith(color: AppColors.of(context).textSecondary);
    final user = ref.watch(authProvider).user;

    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('Delete Account')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              Text('Permanently delete your account',
                  style: theme.textTheme.headlineSmall),
              const SizedBox(height: 12),
              Text(
                  'This deletes your profile, posts, stories, comments and '
                  'messages, and removes you from your friends’ lists. It '
                  'can’t be undone. Some older photos and videos can take up '
                  'to 30 days to be removed from storage.',
                  style: secondary),
              if (AppLimits.isPaid(user?.subscriptionStatus)) ...[
                const SizedBox(height: 12),
                Text(
                    'Deleting your account doesn’t cancel your subscription. '
                    'Cancel it first so you aren’t charged again.',
                    style: secondary),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _busy
                        ? null
                        : RevenueCatService.showManageSubscriptions,
                    child: const Text('Manage subscription'),
                  ),
                ),
              ],
              if (_sent) ...[
                const SizedBox(height: 24),
                Text('Enter the code we sent to ${user?.email}.',
                    style: secondary),
                const SizedBox(height: 16),
                AccountCodeField(
                  controller: _code,
                  enabled: !_busy,
                  onChanged: (_) => setState(() {}),
                ),
              ],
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
                style: _sent
                    ? FilledButton.styleFrom(
                        backgroundColor: AppColors.error,
                        foregroundColor: Colors.white)
                    : null,
                onPressed:
                    _busy || (_sent && _code.text.length != 6) ? null : _submit,
                child: Text(_busy
                    ? 'Please wait…'
                    : _sent
                        ? 'Delete my account'
                        : 'Email me a code'),
              ),
              TextButton(
                onPressed:
                    _busy ? null : () => Navigator.of(context).maybePop(),
                child: const Text('Keep my account'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
