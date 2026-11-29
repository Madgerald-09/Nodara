import test from 'node:test'
import assert from 'node:assert/strict'
import { resolveEventImage } from '../src/services/eventImages.ts'

test('prefers the explicitly stored cover_image_url before legacy cover_image', () => {
  assert.equal(resolveEventImage({
    cover_image: 'https://images.unsplash.com/photo-legacy',
    cover_image_url: 'https://images.unsplash.com/photo-current?auto=format',
  }), 'https://images.unsplash.com/photo-current?auto=format')
})

test('uses supported legacy image columns when cover_image is empty', () => {
  assert.equal(resolveEventImage({
    cover_image: null,
    cover_image_url: '  ',
    image_url: 'https://cdn.example.test/event.jpg',
    banner: 'https://cdn.example.test/banner.jpg',
  }), 'https://cdn.example.test/event.jpg')
})

test('skips insecure or malformed image values and tries the next supported column', () => {
  assert.equal(resolveEventImage({
    cover_image: 'http://images.example.test/event.jpg',
    cover_image_url: 'javascript:alert(1)',
    image_url: 'https://cdn.example.test/safe.webp',
  }), 'https://cdn.example.test/safe.webp')
  assert.equal(resolveEventImage({ cover_image: 'https://user:pass@cdn.example.test/private.jpg' }), null)
})

test('returns null when no usable event image is present so the UI can show its fallback', () => {
  assert.equal(resolveEventImage({ cover_image: null, image_url: 'not a url' }), null)
})
