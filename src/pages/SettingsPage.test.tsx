import { fireEvent, render, screen } from '@testing-library/react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import SettingsPage from './SettingsPage'

const mocks = vi.hoisted(() => ({ from: vi.fn(), rpc: vi.fn() }))
vi.mock('../contexts/AuthContext', () => ({
  useAuth: () => ({
    client: { from: mocks.from, rpc: mocks.rpc },
    company: { id: 'company-1', base_currency: 'GHS' },
    user: { id: 'owner-1' },
    permissions: ['procurement.read', 'procurement.approval.configure', 'procurement.approval.delegate'],
  }),
}))

function builder(data: unknown[] = []) {
  const result = { data, error: null }
  const b: Record<string, unknown> = {}
  for (const method of ['select','eq','in','order']) b[method] = vi.fn(() => b)
  b.then = (resolve: (value: typeof result) => unknown, reject?: (reason: unknown) => unknown) => Promise.resolve(result).then(resolve,reject)
  return b
}
function renderPage() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(<QueryClientProvider client={queryClient}><SettingsPage /></QueryClientProvider>)
}

describe('approval policy Settings workspace', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    mocks.from.mockImplementation((table: string) => {
      if (table === 'roles') return builder([{ id: 'owner-role', code: 'owner', name: 'Owner' }])
      if (table === 'role_permissions') return builder([{ role_id: 'owner-role', permissions: { code: 'procurement.approve' } }])
      if (table === 'company_memberships') return builder([{ user_id: 'owner-1', role_id: 'owner-role', status: 'active' }])
      return builder([])
    })
    mocks.rpc.mockResolvedValue({ data: 'new-record', error: null })
  })

  it('shows approval policy summary and empty state', async () => {
    renderPage()
    expect(screen.getByRole('heading', { name: 'Settings' })).toBeInTheDocument()
    expect(await screen.findByText('No approval rules configured')).toBeInTheDocument()
    expect(screen.getByRole('tab', { name: /approval rules/i })).toHaveAttribute('aria-selected', 'true')
  })

  it('opens the standard approval rule popup form', async () => {
    renderPage()
    fireEvent.click(await screen.findByRole('button', { name: /add rule/i }))
    expect(screen.getByRole('dialog', { name: /new approval rule/i })).toBeInTheDocument()
    expect(screen.getByLabelText('Approval level')).toBeInTheDocument()
    expect(screen.getByLabelText('Minimum amount (GHS)')).toBeInTheDocument()
    expect(screen.getByLabelText('Effective from')).toBeInTheDocument()
  })

  it('switches to the delegation register', async () => {
    renderPage()
    fireEvent.click(await screen.findByRole('tab', { name: /delegations/i }))
    expect(await screen.findByText('No delegations recorded')).toBeInTheDocument()
  })
})
