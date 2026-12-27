import { AppError } from '../middleware/errorHandler';

const IMAGES = ['image/jpeg', 'image/png', 'image/heic', 'image/heif', 'image/webp', 'image/gif'];
const VIDEOS = ['video/mp4', 'video/quicktime'];

/** Storage serves files as the type they were uploaded with, so web pages and SVGs are refused. */
export function assertUploadType(value: unknown, allowed: 'images' | 'images and videos'): asserts value is string {
  if (typeof value !== 'string' || !value) throw new AppError(400, 'content_type is required');
  if (!IMAGES.includes(value) && !(allowed === 'images and videos' && VIDEOS.includes(value))) {
    throw new AppError(400, 'This file type isn’t supported.');
  }
}
