import express from 'express';
import cors from 'cors';
import cookieParser from 'cookie-parser';
import { config } from './config';
import { standardLimit } from './middleware/rateLimit';
import { errorHandler } from './middleware/errorHandler';
import { router } from './routes';
import { adminRouter } from './routes/admin';
import { unsubscribeRouter } from './routes/unsubscribe';
import { signInRouter } from './routes/signIn';
import { newsletterRouter } from './routes/newsletter';
import { serveOpenApiDocs } from './openapi';
import { corsOrigin } from './lib/cors';
import { measureHttp } from './performance';

export const app = express();

app.set('trust proxy', 1);
app.disable('x-powered-by');
app.use(measureHttp);
app.use(cors({ origin: corsOrigin, credentials: true }));
// Cookie parser used only by /admin (the API auth uses Bearer
// headers). Mounted globally so the admin router can read signed
// cookies without further setup.
app.use(cookieParser(config.cookieSecret));
app.use(standardLimit);
// Contacts and encryption keys can be larger. Their routes read the body
// themselves, after sign-in is checked.
const json = express.json({ limit: '100kb' });
app.use((req, res, next) =>
  /^\/v1\/(contacts|devices)\//i.test(req.path) ? next() : json(req, res, next));

serveOpenApiDocs(app);
app.use('/v1', router);
// Admin web UI. Single-operator dashboard for quick fixes; gated
// by the ADMIN_USER_IDS env var allowlist + OTP auth. See
// src/routes/admin.ts.
app.use('/admin', adminRouter);
// Public, no-auth unsubscribe endpoint reached from the footer
// of marketing broadcast emails. Token-signed (HMAC) so anyone
// with the link can act on it without an active session.
app.use('/unsubscribe', unsubscribeRouter);
app.use('/newsletter', newsletterRouter);
app.use('/sign-in', signInRouter);

app.get('/health', (_req, res) => {
  res.json({ status: 'ok' });
});

app.use(errorHandler);
