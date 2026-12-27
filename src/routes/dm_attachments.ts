// Phase 1g: E2EE DM attachment presigned URLs.
//
// The actual encryption + key management happens client-side (see
// mobile/rust/src/api/attachments.rs — ChaCha20-Poly1305 under a
// random per-blob file key). The server is a dumb blob store here:
// it hands out presigned PUT URLs for upload and presigned GET URLs
// for download, both scoped to a `dm/` key prefix. The ciphertext
// lives in the same DO Spaces bucket as feed media but with a
// `private` ACL so the CDN can't serve it.
//
// Authorization: any authenticated user can request an upload URL.
// The client embeds the key inside the E2EE message envelope, so the
// server can't tell which message a blob belongs to. Downloads are
// limited to the uploader and anyone in a conversation they have
// written to. Without the per-blob file key, the bytes are opaque.

import { Router } from 'express';
import { v4 as uuidv4 } from 'uuid';
import { asyncHandler } from '../helpers';
import { assertUploadType } from '../lib/uploadTypes';
import { uploadLimit } from '../middleware/rateLimit';
import { AppError } from '../middleware/errorHandler';
import { config } from '../config';
import { query } from '../db/pool';
import {
  getPresignedPrivateUploadUrl,
  getPresignedDownloadUrl,
} from '../storage';

const router = Router();

const isDev = () =>
  config.nodeEnv === 'development' || config.nodeEnv === 'test';

// POST /upload-url — Get a presigned PUT URL for uploading an
// encrypted attachment blob. Body: { content_type }.
// Response: { key, upload_url }. Client PUTs the ciphertext bytes
// to upload_url, then embeds `key` inside the E2EE message envelope.
router.post(
  '/upload-url',
  uploadLimit,
  asyncHandler(async (req: any, res: any) => {
    const { content_type } = req.body;
    assertUploadType(content_type, 'images and videos');

    const key = `dm/${uuidv4()}`;
    await query(
      `INSERT INTO dm_attachment_objects (object_key, uploaded_by_user_id)
       VALUES ($1, $2)`,
      [key, req.user!.userId],
    );
    // Most blobs are opaque ciphertext — client hint what kind of
    // decrypted payload it is (image/jpeg, video/mp4 etc) so the
    // server can set the right Content-Type on the object. Doesn't
    // affect decryption, just helps when recipients fetch + render.
    //
    // Dev/test: skip the real S3 round trip so credentials aren't
    // required to boot the API. The returned URL won't actually
    // accept uploads in dev, but that's fine — this env uses the
    // local uploads/ dir and dm-attachments isn't exercised by
    // mobile in dev E2E tests.
    let uploadUrl: string;
    if (isDev()) {
      const host = req.get('x-forwarded-host') || req.get('host');
      const proto = req.get('x-forwarded-proto') || req.protocol;
      uploadUrl = `${proto}://${host}/v1/posts/upload/${key.replace('/', '-')}`;
    } else {
      uploadUrl = await getPresignedPrivateUploadUrl(key, content_type);
    }

    res.json({ key, upload_url: uploadUrl });
  }),
);

// GET /:key — Return a presigned GET URL for downloading an
// encrypted attachment. 5-min TTL by default; if the URL leaks,
// it stops working quickly.
//
// The `:key` path catches the full `dm/<uuid>` — Express'
// wildcard-in-path semantics are fiddly, so we take the id as a
// separate param and reconstruct.
router.get(
  '/:id',
  asyncHandler(async (req: any, res: any) => {
    const { id } = req.params;
    if (!id || typeof id !== 'string' || !/^[a-f0-9-]+$/i.test(id)) {
      throw new AppError(400, 'invalid attachment id');
    }
    const key = `dm/${id}`;
    // Blobs from before uploads were recorded have no owner to check.
    const { rows: [blob] } = await query(
      `SELECT d.uploaded_by_user_id = $2 OR EXISTS (
          SELECT 1 FROM conversation_members cm
          JOIN messages m ON m.conversation_id = cm.conversation_id AND m.sender_id = d.uploaded_by_user_id
          WHERE cm.user_id = $2) AS allowed
       FROM dm_attachment_objects d WHERE d.object_key = $1`, [key, req.user!.userId]);
    if (blob && !blob.allowed) throw new AppError(404, 'Attachment not found');
    let downloadUrl: string;
    if (isDev()) {
      const host = req.get('x-forwarded-host') || req.get('host');
      const proto = req.get('x-forwarded-proto') || req.protocol;
      downloadUrl = `${proto}://${host}/v1/posts/upload/${id}`;
    } else {
      downloadUrl = await getPresignedDownloadUrl(key, 300);
    }
    res.json({ download_url: downloadUrl });
  }),
);

export default router;
