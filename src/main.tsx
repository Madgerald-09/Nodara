import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import App from './App.tsx'
import { AppErrorBoundary } from './components/AppErrorBoundary'
import { ClientProvider } from '@solana/react'
import { solanaClient } from './lib/solana'
import './StitchVisualRefresh.css'

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <AppErrorBoundary><ClientProvider client={solanaClient}><App /></ClientProvider></AppErrorBoundary>
  </StrictMode>,
)
