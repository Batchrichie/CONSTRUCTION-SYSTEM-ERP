import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { MemoryRouter } from 'react-router-dom'
import ProcurementPage from './ProcurementPage'

const mocks = vi.hoisted(() => ({ from: vi.fn(), rpc: vi.fn() }))
vi.mock('../contexts/AuthContext', () => ({
  useAuth: () => ({
    client: { from: mocks.from, rpc: mocks.rpc },
    company: { id: 'company-1', base_currency: 'GHS' },
    user: { id: 'user-1' },
    permissions: ['procurement.read', 'procurement.manage', 'procurement.approve'],
    roleCode: 'owner',
  }),
}))
function builder(data: unknown[] = []) {
  const result = { data, error: null }
  const b: Record<string, unknown> = {}
  for (const method of ['select','eq','not','order','neq','in','gt']) b[method] = vi.fn(() => b)
  b.then = (resolve: (value: typeof result) => unknown, reject?: (reason: unknown) => unknown) => Promise.resolve(result).then(resolve,reject)
  return b
}
function renderPage() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(<MemoryRouter><QueryClientProvider client={queryClient}><ProcurementPage /></QueryClientProvider></MemoryRouter>)
}
describe('purchase requisitions workspace', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    mocks.from.mockImplementation(() => builder())
    mocks.rpc.mockResolvedValue({ data: 'requisition-1', error: null })
  })
  it('shows the requisition register and summary metrics', async () => {
    renderPage()
    expect(screen.getByRole('heading', { name: 'Purchase Requisitions' })).toBeInTheDocument()
    expect(await screen.findByText('No purchase requisitions found')).toBeInTheDocument()
    expect(mocks.from).toHaveBeenCalledWith('purchase_requisition_totals')
  })
  it('opens the standard popup form for a new requisition', async () => {
    renderPage()
    fireEvent.click(screen.getByRole('button', { name: /new requisition/i }))
    expect(await screen.findByRole('dialog', { name: /new purchase requisition/i })).toBeInTheDocument()
    expect(screen.getByLabelText('Project')).toBeInTheDocument()
    expect(screen.getByLabelText('Purpose / justification')).toBeInTheDocument()
    expect(screen.getByRole('heading', { name: 'Requested items or services' })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /save draft/i })).toBeInTheDocument()
    expect(screen.getByText(/does not place an order or post an accounting entry/i)).toBeInTheDocument()
  })
  it('allows adding and removing requested item lines', async () => {
    renderPage()
    fireEvent.click(screen.getByRole('button', { name: /new requisition/i }))
    fireEvent.click(screen.getByRole('button', { name: /add line/i }))
    expect(screen.getAllByLabelText('Item description')).toHaveLength(2)
    fireEvent.click(screen.getAllByRole('button', { name: /remove line/i })[1])
    await waitFor(() => expect(screen.getAllByLabelText('Item description')).toHaveLength(1))
  })
})
