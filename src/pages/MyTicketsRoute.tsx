import { ClientProvider } from '@solana/react'
import { solanaClient } from '../lib/solana'
import { MyTicketsApp } from './MyTicketsApp'
import type { NavigateFunction } from './OrganiserApp'

export function MyTicketsRoute({ navigate }: { navigate: NavigateFunction }) {
  return <ClientProvider client={solanaClient}><MyTicketsApp navigate={navigate}/></ClientProvider>
}
