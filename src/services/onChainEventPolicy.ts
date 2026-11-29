import { AnchorProvider, Program, type Wallet } from '@coral-xyz/anchor'
import { Buffer } from 'buffer'
import { Connection, PublicKey, Transaction, VersionedTransaction } from '@solana/web3.js'
import type { WalletAccount } from '@wallet-standard/base'
import type { UiWallet } from '@wallet-standard/ui-core'
import { getWalletFeature } from '@wallet-standard/ui-features'
import type { NodaraTickets } from '../idl/nodara_tickets'
import { solanaConfigurationError, solanaProgramConfigurationError, solanaProgramId, solanaRpcUrl, solanaTicketIdl } from '../lib/solana'

const DEVNET_GENESIS_HASH = 'EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrZBG'
const PROGRAM_ID = new PublicKey(solanaProgramId ?? solanaTicketIdl.address)

export type EventPolicyWallet = { account: WalletAccount; wallet: UiWallet }
export type OnChainEventPolicy = { eventAccount: string; organizerWallet: string; transfersAllowed: boolean }

export async function readOnChainEventPolicy(eventId: string): Promise<OnChainEventPolicy | null> {
  const connection = await createDevnetConnection()
  const eventBytes = uuidBytes(eventId)
  const [eventPda] = PublicKey.findProgramAddressSync([Buffer.from('event'), eventBytes], PROGRAM_ID)
  const info = await connection.getAccountInfo(eventPda, 'confirmed')
  if (!info) return null
  if (!info.owner.equals(PROGRAM_ID)) throw new Error('The event PDA is owned by a different Solana program.')
  // EventRecord's layout is defined by the bundled IDL: discriminator (8), event ID (16), organiser (32), policy (1), bump (1).
  const data = info.data
  const discriminator = Buffer.from([150, 209, 156, 235, 9, 198, 56, 184])
  if (data.length !== 58 || !data.subarray(0, 8).equals(discriminator)) throw new Error('The Devnet event account does not match the expected NODARA EventRecord layout.')
  if (!data.subarray(8, 24).equals(eventBytes)) throw new Error('The on-chain event ID does not match this NODARA event.')
  const policy = data[56]
  if (policy !== 0 && policy !== 1) throw new Error('The on-chain event has an invalid transfer policy value.')
  return { eventAccount: eventPda.toBase58(), organizerWallet: new PublicKey(data.subarray(24, 56)).toBase58(), transfersAllowed: policy === 1 }
}

export async function setOnChainEventTransfers(input: {
  eventId: string
  eventTitle: string
  transfersAllowed: boolean
  connected: EventPolicyWallet
}): Promise<{ signature: string; policy: OnChainEventPolicy }> {
  const connection = await createDevnetConnection()
  const organizer = parsePublicKey(input.connected.account.address)
  const eventBytes = uuidBytes(input.eventId)
  const [eventPda] = PublicKey.findProgramAddressSync([Buffer.from('event'), eventBytes], PROGRAM_ID)
  const info = await connection.getAccountInfo(eventPda, 'confirmed')
  if (!info || !info.owner.equals(PROGRAM_ID)) throw new Error('This event has no valid account on the configured Devnet program.')
  const wallet = makeAnchorWallet(input.connected, organizer)
  const provider = new AnchorProvider(connection, wallet, { commitment: 'confirmed', preflightCommitment: 'confirmed' })
  const program = new Program<NodaraTickets>(solanaTicketIdl as NodaraTickets, provider)
  const current = await program.account.eventRecord.fetch(eventPda)
  if (!Buffer.from(current.eventId).equals(eventBytes)) throw new Error('On-chain event identity does not match this NODARA event.')
  if (!current.organizer.equals(organizer)) throw new Error('Connect the wallet recorded as this event’s on-chain organiser.')
  if (current.transfersAllowed === input.transfersAllowed) {
    return { signature: '', policy: { eventAccount: eventPda.toBase58(), organizerWallet: organizer.toBase58(), transfersAllowed: current.transfersAllowed } }
  }

  const transaction = await program.methods.setTransferPolicy(input.transfersAllowed)
    .accountsStrict({ organizer, event: eventPda }).transaction()
  transaction.feePayer = organizer
  transaction.recentBlockhash = (await connection.getLatestBlockhash('confirmed')).blockhash
  // Simulate program execution before requesting the organiser's signature.
  const simulation = await connection.simulateTransaction(transaction)
  if (simulation.value.err) throw new Error(`Devnet rejected the transfer-policy change during simulation: ${simulation.value.logs?.slice(-4).join(' ') || JSON.stringify(simulation.value.err)}`)
  const fee = await connection.getFeeForMessage(transaction.compileMessage(), 'confirmed')
  const feeLabel = fee.value === null ? 'unknown' : `${(fee.value / 1_000_000_000).toFixed(6)} SOL`
  const action = input.transfersAllowed ? 'Allow ticket transfers' : 'Disable ticket transfers'
  if (!window.confirm(`Simulation passed. ${action} for “${input.eventTitle}” on Solana Devnet? Only the current on-chain organiser can change this policy. The organiser wallet pays the network fee (estimated ${feeLabel}).`)) {
    throw new Error('Transfer policy change cancelled. No wallet signature was requested.')
  }

  let signature: string
  try {
    signature = await provider.sendAndConfirm(transaction, [], { commitment: 'confirmed', preflightCommitment: 'confirmed' })
  } catch (error) {
    throw new Error(transactionError(error), { cause: error })
  }

  const verified = await program.account.eventRecord.fetch(eventPda, 'confirmed')
  if (!verified.organizer.equals(organizer) || verified.transfersAllowed !== input.transfersAllowed) {
    throw new Error(`Transaction ${signature} confirmed, but the event policy could not be independently read back. Refresh the event before retrying.`)
  }
  return { signature, policy: { eventAccount: eventPda.toBase58(), organizerWallet: organizer.toBase58(), transfersAllowed: verified.transfersAllowed } }
}

async function createDevnetConnection() {
  if (solanaConfigurationError) throw new Error(solanaConfigurationError)
  if (!solanaProgramId || solanaProgramConfigurationError) throw new Error(solanaProgramConfigurationError ?? 'The Devnet program is not configured.')
  const connection = new Connection(solanaRpcUrl, 'confirmed')
  if (await connection.getGenesisHash() !== DEVNET_GENESIS_HASH) throw new Error('Configured RPC is not Solana Devnet. No transaction was sent.')
  return connection
}

function makeAnchorWallet(connected: EventPolicyWallet, publicKey: PublicKey): Wallet {
  const feature = getWalletFeature(connected.wallet, 'solana:signTransaction') as {
    signTransaction?: (input: { account: WalletAccount; transaction: Uint8Array; chain: string }) => Promise<readonly { signedTransaction: Uint8Array }[]>
  }
  if (!feature.signTransaction) throw new Error('Connect a wallet that can sign Solana Devnet transactions.')
  const sign = async <T extends Transaction | VersionedTransaction>(transaction: T): Promise<T> => {
    if (!(transaction instanceof Transaction)) throw new Error('This policy workflow currently supports legacy transactions only.')
    const [result] = await feature.signTransaction!({
      account: connected.account,
      transaction: transaction.serialize({ requireAllSignatures: false, verifySignatures: false }),
      chain: 'solana:devnet',
    })
    if (!result) throw new Error('Wallet did not return a signed transaction.')
    return Transaction.from(result.signedTransaction) as T
  }
  return { publicKey, signTransaction: sign, signAllTransactions: async (transactions: Transaction[]) => Promise.all(transactions.map(sign)) } as unknown as Wallet
}

function uuidBytes(value: string) {
  const normalized = value.replaceAll('-', '')
  if (!/^[0-9a-f]{32}$/i.test(normalized)) throw new Error('The event ID is not a valid UUID.')
  return Buffer.from(normalized, 'hex')
}

function parsePublicKey(value: string) {
  try { return new PublicKey(value) } catch { throw new Error('Reconnect a valid Solana organiser wallet.') }
}

function transactionError(error: unknown) {
  const message = error instanceof Error ? error.message : String(error)
  if (/reject|declin|cancel/i.test(message)) return 'Wallet signature was rejected. The on-chain policy was not changed.'
  if (/insufficient funds|not enough sol|fee payer|insufficient lamports/i.test(message)) return 'The organiser wallet needs Devnet SOL to pay the network fee.'
  if (/timeout|blockhash|rpc|failed to fetch|network/i.test(message)) return 'Devnet could not confirm the policy change. Check wallet activity before retrying.'
  return `Devnet policy update failed: ${message}`
}
