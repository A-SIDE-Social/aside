import { config } from './config';
import { AppError } from './middleware/errorHandler';
import { FailureReason } from './lib/failureReason';
import { measureStage } from './performance';

export class OtpDeliveryError extends AppError {
  constructor(status: number, message: string, reason: FailureReason, public readonly definitelyRejected: boolean) {
    super(status, message, reason,
      definitelyRejected ? 'otp_delivery_failed' : 'otp_delivery_uncertain', 30);
  }
}

function deliveryError(error: unknown): OtpDeliveryError {
  // The Postmark SDK exposes numeric code/statusCode. Its message and the
  // inactive-recipient error's recipients array can contain private addresses.
  const provider = error as { code?: unknown; statusCode?: unknown; message?: unknown } | null;
  let reason: FailureReason = 'email_provider_unavailable';
  if (provider?.statusCode === 401) reason = 'email_auth_failure';
  else if (provider?.statusCode === 429) reason = 'email_rate_limited';
  else if (provider?.statusCode === 422 && provider?.code === 406) {
    return new OtpDeliveryError(422, 'Unable to deliver a code to this email address. Try another address or contact support.', 'email_recipient_rejected', true);
  } else if (provider?.statusCode === 422 && provider?.code === 300 &&
      typeof provider.message === 'string' && /^Error parsing ['"]To['"]:/i.test(provider.message)) {
    // Code 300 also covers sender/configuration failures. Only this explicit
    // recipient parsing failure is actionable by the person entering an email.
    return new OtpDeliveryError(422, 'Please check your email address and try again.', 'email_recipient_rejected', true);
  } else if (provider?.statusCode === 422) reason = 'email_request_rejected';
  const status = provider?.statusCode;
  const definitelyRejected = typeof status === 'number' && status >= 400 && status < 500 && status !== 408;
  return new OtpDeliveryError(503, 'Unable to send a login code right now. Please try again shortly.', reason, definitelyRejected);
}

/**
 * Send an OTP email via Postmark.
 *
 * In dev/test mode, delivery is skipped without logging addresses or codes.
 */
export type EmailOtpPurpose = 'login' | 'messaging-device-change';

export async function sendOtpEmail(email: string, code: string, purpose: EmailOtpPurpose = 'login'): Promise<void> {
  const isDev = config.nodeEnv === 'development' || config.nodeEnv === 'test';

  if (isDev) {
    console.log('[OTP] Delivery skipped in development');
    return;
  }

  if (!config.postmarkApiToken) {
    console.warn('[OTP] Email delivery unavailable', { reason: 'email_not_configured' });
    throw new OtpDeliveryError(503, 'Unable to send a login code right now. Please try again shortly.', 'email_not_configured', true);
  }

  await measureStage('otp_delivery', async () => {
    try {
      const { ServerClient } = await import('postmark');
      // SDK timeout is in seconds (its default is 180). Do not automatically
      // retry: a transport failure can occur after the provider accepted mail.
      const client = new ServerClient(config.postmarkApiToken, { timeout: 10 });

      await client.sendEmail({
        From: config.otpFromEmail,
        To: email,
        Subject: purpose === 'login' ? `${code} is your login code` : `${code} confirms your messaging device change`,
        TextBody: [
          purpose === 'login' ? `Your login code is: ${code}` : `Your messaging device-change code is: ${code}`,
          '',
          ...(purpose === 'messaging-device-change' ? [
            'Use this only if you chose to move A/SIDE messaging to another device or login.',
            'This changes the messaging encryption registration. It does not transfer old message history.', '',
          ] : []),
          'It expires in 10 minutes.',
          '',
          'If you didn\'t request this, you can safely ignore this email.',
        ].join('\n'),
        MessageStream: 'outbound',
      });
    } catch (error) {
      const failure = deliveryError(error);
      // Keep failures diagnosable when private metrics are disabled, without
      // serializing the provider error (which may contain addresses/tokens).
      console.warn('[OTP] Email delivery failed', { reason: failure.reason });
      throw failure;
    }
  });
}

export async function sendMessagingChangedEmail(email: string): Promise<void> {
  if (config.nodeEnv !== 'production' || !config.postmarkApiToken) return;
  const { ServerClient } = await import('postmark');
  await new ServerClient(config.postmarkApiToken, { timeout: 10 }).sendEmail({
    From: config.otpFromEmail,
    To: email,
    Subject: 'A/SIDE messaging was set up again',
    TextBody: [
      'Messaging on your A/SIDE account was just set up again.',
      '',
      'This is expected if you signed in on a new phone, or signed out and back in.',
      '',
      `If this wasn't you, contact ${config.supportEmail}.`,
    ].join('\n'),
    MessageStream: 'outbound',
  });
}
