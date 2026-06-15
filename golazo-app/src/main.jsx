import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import App from './App.jsx'
import { WalletProvider } from './lib/wallet'
import { MarketsProvider } from './lib/markets'

createRoot(document.getElementById('root')).render(
  <StrictMode>
    <WalletProvider>
      <MarketsProvider>
        <App />
      </MarketsProvider>
    </WalletProvider>
  </StrictMode>,
)
