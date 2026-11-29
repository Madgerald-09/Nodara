import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const DEVNET_GENESIS_HASH = 'EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrZBG'
const files = [
  'src/services/onChainTicketRegistration.ts',
  'src/services/onChainTicketTransfer.ts',
  'src/services/onChainTicketCheckIn.ts',
  'src/services/onChainEventPolicy.ts',
  'src/services/solanaService.ts',
  'supabase/functions/verify-solana-ticket/index.ts',
  'supabase/functions/verify-solana-transfer/index.ts',
  'supabase/functions/verify-solana-check-in/index.ts',
  'supabase/functions/claim-transferred-ticket/index.ts',
  'supabase/functions/reconcile-solana-tickets/reconciliation.ts',
]

test('all Solana client and verifier paths pin to the full Devnet genesis hash', async () => {
  for (const file of files) {
    const source = await readFile(new URL(`../${file}`, import.meta.url), 'utf8')
    assert.ok(source.includes(DEVNET_GENESIS_HASH), `${file} must use the verified full Devnet genesis hash`)
    assert.ok(!source.includes('EtWTRABZaYq6iMfeYKouRu166VU2xqa1\''), `${file} must not use the truncated hash`)
  }
})

test('bundled ticket IDL pins to the deployed Devnet program', async () => {
  const idl = JSON.parse(await readFile(new URL('../src/idl/nodara_tickets.json', import.meta.url), 'utf8'))
  assert.equal(idl.address, 'CrNexJmcsgEnjAUW3fLeMQNP1k8kcSGm1wn8vYKBUwf')
})
