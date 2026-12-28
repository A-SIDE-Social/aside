const BG = '#FBFAF7';
const TEXT = '#1A1719';
const MUTED = '#7A7578';

/** A small standalone page for links in emails. Nothing passed in is escaped. */
export function renderPage(opts: { title: string; message: string; button?: string }): string {
  return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <meta name="robots" content="noindex,nofollow">
  <title>${opts.title} · A/SIDE</title>
</head>
<body style="margin:0;padding:0;background:${BG};color:${TEXT};font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;">
  <div style="max-width:480px;margin:0 auto;padding:96px 24px;text-align:center;">
    <div style="font-family:Georgia,'Times New Roman',serif;font-style:italic;font-size:18px;letter-spacing:0.04em;margin-bottom:48px;">A/SIDE</div>
    <h1 style="margin:0 0 16px;font-family:Georgia,'Times New Roman',serif;font-weight:600;font-size:30px;letter-spacing:-0.01em;line-height:1.2;">${opts.title}</h1>
    <p style="margin:0;font-size:16px;line-height:1.6;color:${MUTED};">${opts.message}</p>${opts.button ? `
    <form method="post" style="margin:32px 0 0;">
      <button type="submit" style="padding:14px 28px;border:0;border-radius:999px;background:${TEXT};color:${BG};font:inherit;font-size:16px;cursor:pointer;">${opts.button}</button>
    </form>` : ''}
  </div>
</body>
</html>`;
}
