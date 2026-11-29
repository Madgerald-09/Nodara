import { ClientProvider } from '@solana/react'
import { solanaClient } from '../lib/solana'
import { OrganiserApp } from './OrganiserApp'
import type { NavigateFunction } from './OrganiserApp'

export function OrganiserRoute({ pathname, navigate }: { pathname: string; navigate: NavigateFunction }) {
  return <ClientProvider client={solanaClient}><OrganiserApp pathname={pathname} navigate={navigate}/></ClientProvider>
}
