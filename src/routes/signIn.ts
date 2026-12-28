import { Router, Request, Response } from 'express';
import { asyncHandler } from '../helpers';
import { renderPage } from '../lib/publicPage';
import { clearWrongCodes, readUnlockToken } from '../services/emailOtp';

// Reached from the email sent when an address has had too many wrong codes.
// Mail apps open links by themselves to preview them, so opening the page
// changes nothing until the button is pressed. The form posts back to the
// same address, which carries the token.
export const signInRouter = Router();

function read(req: Request, res: Response): string | null {
  res.set({ 'Cache-Control': 'private, no-store', 'Referrer-Policy': 'no-referrer' });
  const key = readUnlockToken(req.query.token);
  if (!key) {
    res.status(400).type('html').send(renderPage({
      title: 'This link has expired.',
      message: 'Request a new code in A/SIDE and use the link in that email.',
    }));
  }
  return key;
}

signInRouter.get('/unlock', (req, res) => {
  if (!read(req, res)) return;
  res.type('html').send(renderPage({
    title: 'Trying to sign in?',
    message: 'Someone entered too many wrong codes for your email. If you’re signing in now, continue and your code will work.',
    button: 'Continue',
  }));
});

signInRouter.post('/unlock', asyncHandler(async (req: Request, res: Response) => {
  const key = read(req, res);
  if (!key) return;
  await clearWrongCodes(key);
  res.type('html').send(renderPage({
    title: 'You can sign in now.',
    message: 'Go back to A/SIDE and enter the code from your email. If it has expired, request a new one.',
  }));
}));
