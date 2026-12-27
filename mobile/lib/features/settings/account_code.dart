import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/config/env.dart';

/// Error text shared by the screens that confirm a change by email. Never
/// repeats anything from the request.
String accountChangeError(Object error) {
  final data = error is DioException ? error.response?.data : null;
  if (error is DioException && error.response == null) {
    return 'No connection. Nothing was changed. Please try again.';
  }
  return switch (data is Map ? data['code'] : null) {
    'otp_invalid' =>
      'That code is incorrect or expired. Check your email and try again.',
    'otp_attempt_limit' => 'Too many attempts. Request a new code.',
    'otp_cooldown' => 'Please wait a little before requesting another code.',
    'auth_rate_limited' => 'Too many attempts. Please try again later.',
    'otp_delivery_failed' =>
      'We couldn’t send a code to that address. Check it and try again.',
    'email_unavailable' => 'That email can’t be used. Try another one.',
    'email_change_restart' => 'This took too long. Please start again.',
    _ => 'Something went wrong and nothing was changed. Please try again, or '
        'contact ${Env.supportEmail}.',
  };
}

class AccountCodeField extends StatelessWidget {
  const AccountCodeField(
      {super.key,
      required this.controller,
      required this.enabled,
      this.onChanged});

  final TextEditingController controller;
  final bool enabled;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        enabled: enabled,
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(6),
        ],
        autofillHints: const [AutofillHints.oneTimeCode],
        decoration: const InputDecoration(labelText: 'Six-digit code'),
        onChanged: onChanged,
      );
}
