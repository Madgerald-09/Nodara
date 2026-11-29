export type SolanaWalletBrowseLinks = { phantom: string; solflare: string }

/**
 * Build wallet in-app-browser links without forwarding query strings or hashes.
 * Auth/session tokens are sometimes stored in those locations and must never be
 * copied into a third-party deep link.
 */
export function createSolanaWalletBrowseLinks(pageHref: string): SolanaWalletBrowseLinks | null {
  try {
    const page = new URL(pageHref)
    const localDevelopment = page.protocol === 'http:' && ['localhost', '127.0.0.1', '[::1]'].includes(page.hostname)
    if (page.protocol !== 'https:' && !localDevelopment) return null
    if (page.username || page.password) return null

    const origin = page.origin
    const target = `${origin}${page.pathname}`
    return {
      phantom: `https://phantom.com/ul/browse/${encodeURIComponent(target)}?ref=${encodeURIComponent(origin)}`,
      solflare: `https://solflare.com/ul/v1/browse/${encodeURIComponent(target)}?ref=${encodeURIComponent(origin)}`,
    }
  } catch {
    return null
  }
}
