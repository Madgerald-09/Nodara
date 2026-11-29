import test from 'node:test'
import assert from 'node:assert/strict'
import { createSolanaWalletBrowseLinks } from '../src/services/solanaWalletLinks.ts'

test('wallet browser links target only the current HTTPS route and omit query/hash data', () => {
  const links = createSolanaWalletBrowseLinks('https://nodara-sigma.vercel.app/my-tickets?access_token=secret#session')
  assert.ok(links)
  const phantom = new URL(links.phantom)
  const solflare = new URL(links.solflare)
  assert.equal(phantom.origin, 'https://phantom.com')
  assert.equal(decodeURIComponent(phantom.pathname.split('/browse/')[1]), 'https://nodara-sigma.vercel.app/my-tickets')
  assert.equal(phantom.searchParams.get('ref'), 'https://nodara-sigma.vercel.app')
  assert.equal(solflare.origin, 'https://solflare.com')
  assert.equal(decodeURIComponent(solflare.pathname.split('/browse/')[1]), 'https://nodara-sigma.vercel.app/my-tickets')
  assert.ok(!links.phantom.includes('access_token'))
  assert.ok(!links.phantom.includes('session'))
})

test('wallet browser links reject insecure remote URLs and credential URLs', () => {
  assert.equal(createSolanaWalletBrowseLinks('http://example.com/my-tickets'), null)
  assert.equal(createSolanaWalletBrowseLinks('https://user:password@example.com/my-tickets'), null)
  assert.equal(createSolanaWalletBrowseLinks('not a url'), null)
})

test('wallet browser links allow local HTTP during local development', () => {
  const links = createSolanaWalletBrowseLinks('http://localhost:5173/my-tickets?code=private')
  assert.ok(links)
  assert.ok(decodeURIComponent(links.phantom).includes('http://localhost:5173/my-tickets'))
  assert.ok(!links.phantom.includes('private'))
})
