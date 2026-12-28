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

export type EmailOtpPurpose = 'login' | 'messaging-device-change' | 'email-change-current' | 'email-change-new'
  | 'account-deletion';

const otpCopy: Record<EmailOtpPurpose, (code: string) => { subject: string; lines: string[] }> = {
  'login': code => ({ subject: `${code} is your login code`, lines: [`Your login code is: ${code}`, ''] }),
  'messaging-device-change': code => ({
    subject: `${code} confirms your messaging device change`,
    lines: [`Your messaging device-change code is: ${code}`, '',
      'Use this only if you chose to move A/SIDE messaging to another device or login.',
      'This changes the messaging encryption registration. It does not transfer old message history.', ''],
  }),
  'email-change-current': code => ({
    subject: `${code} confirms it's you`,
    lines: [`Your code is: ${code}`, '',
      'Use this only if you chose to change the email you use to sign in to A/SIDE.', ''],
  }),
  'email-change-new': code => ({
    subject: `${code} confirms your new email`,
    lines: [`Your code is: ${code}`, '',
      'Enter it in A/SIDE to start signing in with this address.', ''],
  }),
  'account-deletion': code => ({
    subject: `${code} deletes your A/SIDE account`,
    lines: [`Your code is: ${code}`, '',
      'Entering it permanently deletes your A/SIDE account. This can\'t be undone.',
      'If you didn\'t ask for this, someone may be using your account. Don\'t share this code.', ''],
  }),
};

/**
 * Send an OTP email via Postmark.
 *
 * In dev/test mode, delivery is skipped without logging addresses or codes.
 */
export async function sendOtpEmail(email: string, code: string, purpose: EmailOtpPurpose = 'login'): Promise<void> {
  const { subject, lines } = otpCopy[purpose](code);
  await deliver(email, subject, [
    ...lines,
    'It expires in 10 minutes.',
    '',
    'If you didn\'t request this, you can safely ignore this email.',
  ]);
}

/** A login code for an address that has had too many wrong ones. */
export async function sendLockedLoginEmail(email: string, code: string, link: string): Promise<void> {
  await deliver(email, `${code} is your login code`, [
    `Your login code is: ${code}`,
    '',
    'There have been too many wrong codes for this email today, so you need to open this link before the code will work:',
    '',
    link,
    '',
    'The code expires in 10 minutes. If it runs out, open the link first and then request another code.',
    '',
    'If you didn\'t request this, don\'t open the link. You can safely ignore this email.',
  ]);
}

/** Sent instead of a code when the new address already has an account. */
export async function sendAddressInUseEmail(email: string): Promise<void> {
  await deliver(email, 'This email already has an A/SIDE account', [
    'Someone tried to make this the sign-in email for another A/SIDE account.',
    '',
    'You already have an account with this address, so nothing was changed. You can sign in with it as usual.',
    '',
    'If this wasn\'t you, you can safely ignore this email.',
  ]);
}

async function deliver(email: string, subject: string, lines: string[]): Promise<void> {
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
        Subject: subject,
        TextBody: lines.join('\n'),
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

async function sendNotice(email: string, subject: string, lines: string[]): Promise<void> {
  if (config.nodeEnv !== 'production' || !config.postmarkApiToken) return;
  const { ServerClient } = await import('postmark');
  await new ServerClient(config.postmarkApiToken, { timeout: 10 }).sendEmail({
    From: config.otpFromEmail,
    To: email,
    Subject: subject,
    TextBody: lines.join('\n'),
    MessageStream: 'outbound',
  });
}

export async function sendMessagingChangedEmail(email: string): Promise<void> {
  await sendNotice(email, 'A/SIDE messaging was set up again', [
    'Messaging on your A/SIDE account was just set up again.',
    '',
    'This is expected if you signed in on a new phone, or signed out and back in.',
    '',
    `If this wasn't you, contact ${config.supportEmail}.`,
  ]);
}

/** Goes to the previous address. It never names the new one. */
export async function sendEmailChangedNotice(previousEmail: string): Promise<void> {
  await sendNotice(previousEmail, 'Your A/SIDE sign-in email was changed', [
    'Your A/SIDE account now uses a different email address to sign in. This address no longer works for signing in.',
    '',
    `If you didn't make this change, contact ${config.supportEmail} right away.`,
  ]);
}

export async function sendAccountDeletedNotice(email: string): Promise<void> {
  await sendNotice(email, 'Your A/SIDE account was deleted', [
    'Your A/SIDE account has been permanently deleted. Some older photos and videos can take up to 30 days to be removed from storage.',
    '',
    'If you had a paid plan, cancel it in the App Store or Google Play. Deleting your account doesn\'t stop those charges.',
    '',
    `If you didn't do this, contact ${config.supportEmail}.`,
  ]);
}
