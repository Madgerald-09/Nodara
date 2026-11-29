import { useCallback, useEffect, useState } from 'react'
import { useConnectedWallet } from '@solana/kit-plugin-wallet/react'
import { useClient } from '@solana/react'
import type { ClientWithWallet } from '@solana/kit-plugin-wallet'
import { readOnChainEventPolicy, setOnChainEventTransfers, type OnChainEventPolicy } from '../services/onChainEventPolicy'

export function OnChainTransferPolicy({ eventId, eventTitle }: { eventId: string; eventTitle: string }) {
  const connected = useConnectedWallet(useClient() as ClientWithWallet)
  const [policy, setPolicy] = useState<OnChainEventPolicy | null>(null)
  const [loading, setLoading] = useState(true)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const [notice, setNotice] = useState('')

  const load = useCallback(async () => {
    setLoading(true)
    setError('')
    try {
      setPolicy(await readOnChainEventPolicy(eventId))
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : 'Could not read this event’s Devnet transfer policy.')
    } finally {
      setLoading(false)
    }
  }, [eventId])

  useEffect(() => {
    let active = true
    readOnChainEventPolicy(eventId)
      .then(result => { if (active) { setPolicy(result); setError('') } })
      .catch(cause => { if (active) setError(cause instanceof Error ? cause.message : 'Could not read this event’s Devnet transfer policy.') })
      .finally(() => { if (active) setLoading(false) })
    return () => { active = false }
  }, [eventId])

  const connectedAddress = connected?.account.address
  const isOnChainOrganizer = Boolean(policy && connectedAddress === policy.organizerWallet)

  const changePolicy = async (transfersAllowed: boolean) => {
    if (!connected?.signer) { setError('Connect an organiser wallet that supports Devnet transaction signing.'); return }
    if (!isOnChainOrganizer) { setError('Connect the wallet recorded as this event’s on-chain organiser.'); return }
    setBusy(true)
    setError('')
    setNotice('')
    try {
      const result = await setOnChainEventTransfers({
        eventId,
        eventTitle,
        transfersAllowed,
        connected: connected as unknown as Parameters<typeof setOnChainEventTransfers>[0]['connected'],
      })
      setPolicy(result.policy)
      setNotice(result.signature ? `Policy updated on Devnet. Transaction: ${result.signature}` : 'This transfer policy is already active.')
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : 'The transfer policy could not be changed.')
    } finally {
      setBusy(false)
    }
  }

  return <section className="onchain-policy-panel" aria-labelledby={`onchain-policy-${eventId}`}>
    <div className="onchain-policy-heading">
      <div><span className="tiny-label">SOLANA DEVNET</span><h3 id={`onchain-policy-${eventId}`}>Ticket transfer policy</h3></div>
      <button type="button" className="organiser-quiet" onClick={() => void load()} disabled={loading || busy}>Refresh</button>
    </div>
    {loading ? <p className="onchain-policy-copy" role="status">Reading the on-chain event account…</p> : !policy ? <>
      <p className="onchain-policy-copy">This event has no on-chain record yet. Its record is created when the first eligible ticket is registered. Transfers start disabled; the recorded organiser can change the policy here afterward.</p>
      {error && <p className="form-error" role="alert">{error}</p>}
    </> : <>
      <p className="onchain-policy-copy">Transfers are <strong>{policy.transfersAllowed ? 'enabled' : 'disabled'}</strong> in the event account. Only its recorded organiser wallet can change this setting.</p>
      <small className="onchain-policy-address">On-chain organiser: {policy.organizerWallet}</small>
      {connectedAddress && !isOnChainOrganizer && <p className="form-pending" role="status">The connected wallet does not match this event’s on-chain organiser.</p>}
      <div className="onchain-policy-actions">
        <button type="button" className="organiser-button organiser-button-primary" disabled={busy || loading || !connected?.signer || !isOnChainOrganizer || policy.transfersAllowed} onClick={() => void changePolicy(true)}>{busy ? 'Waiting for Devnet…' : 'Enable transfers'}</button>
        <button type="button" className="organiser-button" disabled={busy || loading || !connected?.signer || !isOnChainOrganizer || !policy.transfersAllowed} onClick={() => void changePolicy(false)}>Disable transfers</button>
      </div>
      {!connected?.signer && <small className="onchain-policy-copy">Connect the recorded organiser wallet above to manage this policy.</small>}
      {error && <p className="form-error" role="alert">{error}</p>}
      {notice && <p className="form-success" role="status">{notice}</p>}
    </>}
  </section>
}
