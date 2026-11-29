import { useConnectedWallet, useConnect, useDisconnect, useIsWalletReady, useWalletStatus, useWallets } from '@solana/kit-plugin-wallet/react'
import { useClient } from '@solana/react'
import type { ClientWithWallet } from '@solana/kit-plugin-wallet'
import { useState } from 'react'
import { createSolanaWalletBrowseLinks } from '../services/solanaWalletLinks'

export function SolanaWalletControl() {
  const [actionError, setActionError] = useState('')
  const [walletNotice, setWalletNotice] = useState('')
  const client = useClient() as ClientWithWallet
  const wallets = useWallets(client)
  const connected = useConnectedWallet(client)
  const status = useWalletStatus(client)
  const walletReady = useIsWalletReady(client)
  const connect = useConnect(client)
  const disconnect = useDisconnect(client)

  if (connected) {
    return <div className="solana-wallet-control is-connected" aria-live="polite">
      <span className="solana-wallet-network"><i aria-hidden="true"/>DEVNET</span>
      <span className="solana-wallet-address" title={connected.account.address} aria-label={`Connected wallet ${connected.account.address}`}>
        {connected.account.address.slice(0, 4)}…{connected.account.address.slice(-4)}
      </span>
      <details className="solana-faucet-help"><summary>Need test SOL?</summary><div><p>Use Devnet SOL only. It has no real-world value and is for test fees and account rent.</p><div className="wallet-help-actions"><button type="button" onClick={() => { setActionError(''); setWalletNotice(''); void navigator.clipboard.writeText(connected.account.address).then(() => setWalletNotice('Wallet address copied.')).catch(() => setActionError('Could not copy the wallet address; copy it from the address shown above.')) }}>Copy wallet address</button><a href="https://faucet.solana.com/" target="_blank" rel="noopener noreferrer">Open official Devnet faucet ↗</a></div></div></details>
      <button type="button" className="solana-wallet-disconnect" disabled={disconnect.isRunning} onClick={() => { setActionError(''); void disconnect.dispatchAsync().catch(() => setActionError('Could not disconnect this wallet. Try again.')) }}>
        {disconnect.isRunning ? 'Disconnecting…' : 'Disconnect'}
      </button>
      {actionError && <small role="alert">{actionError}</small>}{walletNotice && <small role="status">{walletNotice}</small>}
    </div>
  }

  const phantomWallets = wallets.filter(wallet => /phantom/i.test(wallet.name))
  const otherWallets = wallets.filter(wallet => !/phantom/i.test(wallet.name))
  const readyToConnect = walletReady && status !== 'reconnecting' && !connect.isRunning
  const mobileWalletLinks = typeof window === 'undefined' ? null : createSolanaWalletBrowseLinks(window.location.href)

  return <div className="solana-wallet-control">
    {phantomWallets.map(wallet => <button key={wallet.name} type="button" className="solana-wallet-connect" disabled={!readyToConnect} onClick={() => {
      setActionError('')
      void connect.dispatchAsync(wallet).catch(() => setActionError('Phantom connection was not completed. Unlock Phantom and approve the connection request.'))
    }}><span className="solana-wallet-connect-mark" aria-hidden="true"><svg viewBox="0 0 20 20" fill="none"><path d="M3.5 6.25h11.75a1.75 1.75 0 0 1 1.75 1.75v6.25A1.75 1.75 0 0 1 15.25 16H4.75A2.75 2.75 0 0 1 2 13.25v-8.5A2.75 2.75 0 0 1 4.75 2h9.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round"/><path d="M13.5 9.5H17v3h-3.5a1.5 1.5 0 1 1 0-3Z" stroke="currentColor" strokeWidth="1.5" strokeLinejoin="round"/></svg></span>{connect.isRunning ? 'Connecting…' : 'Connect Phantom'}</button>)}
    {otherWallets.length > 0 && <label className="sr-only" htmlFor="solana-wallet-select">Connect another Solana wallet</label>}
    {otherWallets.length > 0 && <select id="solana-wallet-select" aria-label="Connect another Solana wallet" disabled={!readyToConnect} defaultValue="" onChange={event => {
      const wallet = otherWallets.find(item => item.name === event.target.value)
      if (wallet) {
        setActionError('')
        void connect.dispatchAsync(wallet).catch(() => setActionError('Wallet connection was not completed. Check the wallet and try again.'))
      }
      event.currentTarget.value = ''
    }}>
      <option value="">{!walletReady || status === 'reconnecting' ? 'Checking for wallets…' : connect.isRunning ? 'Connecting…' : 'Other wallet'}</option>
      {otherWallets.map(wallet => <option key={wallet.name} value={wallet.name}>{wallet.name}</option>)}
    </select>}
    {walletReady && wallets.length === 0 && <details className="wallet-empty-help"><summary>Wallet not detected?</summary><div className="wallet-empty-content"><p>On desktop, install and unlock a Solana wallet extension, then retry. On a phone, open this page inside your wallet app’s browser. You may need to sign in to NODARA again there. Only Solana ticket registration, transfer and on-chain check-in require a wallet; normal discovery and Paystack checkout do not.</p><div className="wallet-help-actions"><a href="https://phantom.app/download" target="_blank" rel="noopener noreferrer">Get Phantom <span aria-hidden="true">↗</span></a>{mobileWalletLinks && <><a href={mobileWalletLinks.phantom}>Open in Phantom <span aria-hidden="true">↗</span></a><a href={mobileWalletLinks.solflare}>Open in Solflare <span aria-hidden="true">↗</span></a></>}<button type="button" onClick={() => window.location.reload()}>Retry detection</button></div><small className="wallet-network-note">NODARA uses Solana Devnet. Do not send Mainnet funds for NODARA test transactions.</small></div></details>}
    {actionError && <small role="alert">{actionError}</small>}
  </div>
}
