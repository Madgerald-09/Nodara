import type { EventRow } from '../types/database'

export const EVENT_IMAGE_FALLBACK = '/event-fallback.svg'

/**
 * Resolve the image columns used by the different event data generations.
 * The current schema uses `cover_image`; older/imported records may still
 * expose one of the aliases below. Only public HTTPS URLs are rendered.
 */
export function resolveEventImage(row: Partial<EventRow>): string | null {
  const candidates = [
    row.cover_image_url,
    row.cover_image,
    row.image_url,
    row.image,
    row.banner,
    row.banner_url,
  ]

  for (const candidate of candidates) {
    if (typeof candidate !== 'string' || !candidate.trim()) continue
    try {
      const url = new URL(candidate.trim())
      if (url.protocol === 'https:' && !url.username && !url.password) return url.toString()
    } catch {
      // Ignore malformed legacy values and continue to the next known column.
    }
  }

  return null
}
