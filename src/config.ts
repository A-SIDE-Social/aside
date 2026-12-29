import { parsePartnerCampaigns } from './services/partnerOffers';

function stripTrailingSlash(value: string): string {
  return value.replace(/\/+$/, '');
}

function envList(name: string, fallback: string[] = []): string[] {
  const raw = process.env[name];
  if (!raw) return fallback;
  return raw
    .split(',')
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
}

const validNodeEnvs = new Set(['development', 'test', 'production']);
const insecureSecretDefaults = new Set([
  'dev-secret',
  'dev-refresh-secret',
  'dev-cookie-secret',
  'change-me',
  'change-me-too',
  'change-me-cookie',
]);

function requireNodeEnv(): 'development' | 'test' | 'production' {
  const value = process.env.NODE_ENV;
  if (!value) {
    throw new Error('[FATAL] NODE_ENV must be explicitly set. Refusing to start.');
  }
  if (!validNodeEnvs.has(value)) {
    throw new Error(
      `[FATAL] NODE_ENV must be one of development, test, production. Got ${value}.`,
    );
  }
  return value as 'development' | 'test' | 'production';
}

const nodeEnv = requireNodeEnv();

function secretOrDefault(name: string, fallback: string): string {
  const value = process.env[name];
  if (
    nodeEnv === 'production' &&
    (!value || insecureSecretDefaults.has(value))
  ) {
    throw new Error(
      `[FATAL] ${name} must be a strong secret in production. Refusing to start.`,
    );
  }
  return value || fallback;
}

function hostnameFromUrl(value: string): string | null {
  try {
    return new URL(value).hostname.toLowerCase();
  } catch {
    return null;
  }
}

const MAX_REVIEW_DAYS = 30;
function reviewCodeExpiry(): number | null {
  const code = process.env.DEV_OTP;
  if (nodeEnv !== 'production' || !code) return null;
  if (!/^\d{6}$/.test(code) || /^(\d)\1+$/.test(code) || '01234567890'.includes(code) || '9876543210'.includes(code)) {
    throw new Error('[FATAL] DEV_OTP must be six unpredictable digits in production. Refusing to start.');
  }
  const expiry = Date.parse(process.env.DEV_OTP_EXPIRES_AT || '');
  if (Number.isNaN(expiry) || expiry > Date.now() + MAX_REVIEW_DAYS * 86400000) {
    throw new Error(`[FATAL] DEV_OTP_EXPIRES_AT must be a date within ${MAX_REVIEW_DAYS} days in production. Refusing to start.`);
  }
  return expiry;
}

const publicAppUrl = stripTrailingSlash(
  process.env.PUBLIC_APP_URL || 'http://localhost:3000',
);
const inviteLinkHost = stripTrailingSlash(
  process.env.INVITE_LINK_HOST || publicAppUrl,
);
const inviteLinkHostName = hostnameFromUrl(inviteLinkHost);

export const config = {
  partnerCampaigns: parsePartnerCampaigns(process.env.PARTNER_OFFERS_JSON || '[]'),
  appleAppId: /^\d+$/.test(process.env.APPLE_APP_ID || '') ? process.env.APPLE_APP_ID! : '6761619806',
  port: parseInt(process.env.PORT || '3000', 10),
  databaseUrl: process.env.DATABASE_URL || 'postgres://aside:aside_dev_password@localhost:5433/aside',
  jwtSecret: secretOrDefault('JWT_SECRET', 'dev-secret'),
  jwtRefreshSecret: secretOrDefault('JWT_REFRESH_SECRET', 'dev-refresh-secret'),
  cookieSecret: secretOrDefault('COOKIE_SECRET', 'dev-cookie-secret'),
  jwtExpiresIn: '15m',
  refreshTokenExpiresIn: '1y',
  s3Region: process.env.S3_REGION || process.env.AWS_REGION || 'us-east-1',
  s3Bucket: process.env.S3_BUCKET || 'aside-media-dev',
  s3Endpoint: process.env.S3_ENDPOINT || '',  // e.g. https://nyc3.digitaloceanspaces.com
  s3AccessKey: process.env.S3_ACCESS_KEY || process.env.AWS_ACCESS_KEY_ID || '',
  s3SecretKey: process.env.S3_SECRET_KEY || process.env.AWS_SECRET_ACCESS_KEY || '',
  // Serve media (except avatars) through time-limited signed links. Requires
  // S3_ACCESS_KEY and S3_SECRET_KEY, since signing happens without an SDK call.
  mediaSignedUrls: process.env.MEDIA_SIGNED_URLS === '1',
  mediaSignedUrlsViaCdn: process.env.MEDIA_SIGNED_URLS_VIA_CDN === '1',
  cdnUrl: process.env.CDN_URL || process.env.CLOUDFRONT_URL || '',  // e.g. https://media.example.com or https://bucket.nyc3.cdn.digitaloceanspaces.com
  nodeEnv,
  devOtp: process.env.DEV_OTP || '',  // Fixed OTP code. In dev/test it applies to every email; in production it applies only to app sign-in for devOtpAllowedEmails, until devOtpExpiresAt.
  devOtpExpiresAt: reviewCodeExpiry(),
  devOtpAllowedEmails: (process.env.DEV_OTP_ALLOWED_EMAILS || '')
    .split(',')
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean),
  postmarkApiToken: process.env.POSTMARK_API_TOKEN || '',
  otpFromEmail: process.env.OTP_FROM_EMAIL || 'noreply@example.com',
  firebaseServiceAccountPath: process.env.FIREBASE_SERVICE_ACCOUNT_PATH || '',
  revenuecatWebhookSecret: process.env.REVENUECAT_WEBHOOK_SECRET || '',
  revenuecatApiKey: process.env.REVENUECAT_API_KEY || '',
  adminUserIds: (process.env.ADMIN_USER_IDS || '').split(',').filter(Boolean),
  publicAppUrl,
  // Where people's browsers reach this API, for links in emails.
  publicApiUrl: stripTrailingSlash(process.env.PUBLIC_API_URL || publicAppUrl),
  corsAllowedOrigins: envList('CORS_ALLOWED_ORIGINS', [publicAppUrl]),
  inviteLinkHost,
  inviteLinkAllowedHosts: envList(
    'INVITE_LINK_ALLOWED_HOSTS',
    inviteLinkHostName ? [inviteLinkHostName] : [],
  ),
  supportEmail: process.env.SUPPORT_EMAIL || 'support@example.com',
  legalTermsUrl: process.env.LEGAL_TERMS_URL || `${publicAppUrl}/terms`,
  legalPrivacyUrl: process.env.LEGAL_PRIVACY_URL || `${publicAppUrl}/privacy`,
  // Resend API key for marketing broadcasts (separate from Postmark
  // which handles transactional OTP). Empty in dev/test; the admin
  // /admin/broadcast page surfaces an explicit "no API key" message
  // when unset rather than silently no-op'ing.
  resendApiKey: process.env.RESEND_API_KEY || '',
  // From address for broadcasts. Should be on a verified sending
  // domain owned by the operator.
  marketingFromEmail:
    process.env.MARKETING_FROM_EMAIL || 'broadcasts@example.com',
  // Reply-to header for broadcasts so users can hit reply and reach
  // a real inbox.
  marketingReplyToEmail:
    process.env.MARKETING_REPLY_TO_EMAIL || process.env.SUPPORT_EMAIL || 'support@example.com',
  // Public-facing URL for the unsubscribe page. The signed token
  // gets appended as ?token=...
  unsubscribeBaseUrl:
    process.env.UNSUBSCRIBE_BASE_URL || `${publicAppUrl}/unsubscribe`,
  // Public-facing URL where the marketing site or App Store-link
  // CTAs in broadcast emails point to. Used inside templates so we
  // can swap to a campaign-tracked link later without code changes.
  marketingCtaUrl:
    process.env.MARKETING_CTA_URL || publicAppUrl,
};

if (config.mediaSignedUrls && (!config.s3AccessKey || !config.s3SecretKey)) {
  throw new Error('[FATAL] MEDIA_SIGNED_URLS requires S3_ACCESS_KEY and S3_SECRET_KEY. Refusing to start.');
}
