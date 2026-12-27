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
  it('shows the sequential approval chain and submits a decision for only the current step', async () => {
    const requisition = {
      id: 'req-1', requisition_number: 'PRQ-TEST-001', project_id: 'project-1',
      requested_by: 'requester-1', needed_by: '2027-01-15', priority: 'normal',
      purpose: 'Purchase materials for the site', status: 'submitted', created_at: '2026-12-27',
      estimated_total: 9500, line_count: 1, submitted_by: 'requester-1',
    }
    const steps = [
      { id: 'step-1', approval_level: 1, required_role_id: 'role-owner', decision: 'pending', acted_by: null, delegated_from: null, delegation_id: null, decision_note: null, decided_at: null },
      { id: 'step-2', approval_level: 2, required_role_id: 'role-admin', decision: 'pending', acted_by: null, delegated_from: null, delegation_id: null, decision_note: null, decided_at: null },
    ]
    const rows: Record<string, unknown[]> = {
      projects: [{ id: 'project-1', project_code: 'ARC-001', name: 'Test Project', status: 'active', currency_code: 'GHS' }],
      cost_codes: [],
      purchase_requisition_totals: [requisition],
      purchase_requisition_items: [{ id: 'line-1', line_number: 1, description: 'Cement', unit: 'bag', quantity: 100, estimated_unit_cost: 95, estimated_line_total: 9500, cost_code_id: null, notes: null }],
      purchase_requisition_status_history: [],
      purchase_requisition_approval_steps: steps,
      roles: [{ id: 'role-owner', code: 'owner', name: 'Owner' }, { id: 'role-admin', code: 'admin', name: 'Administrator' }],
      purchase_requisition_approval_step_history: [],
    }
    mocks.from.mockImplementation((table: string) => builder(rows[table] ?? []))
    renderPage()
    expect(await screen.findByText('PRQ-TEST-001')).toBeInTheDocument()
    fireEvent.click(screen.getByText('PRQ-TEST-001'))
    expect(await screen.findByRole('region', { name: 'Approval routing' })).toBeInTheDocument()
    expect(screen.getByText('Sequential approval routing')).toBeInTheDocument()
    expect(await screen.findByText('Owner')).toBeInTheDocument()
    expect(await screen.findByText('Administrator')).toBeInTheDocument()
    fireEvent.click(screen.getByRole('button', { name: 'Approve', exact: true }))
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith('decide_purchase_requisition_step', {
      p_company_id: 'company-1', p_requisition_id: 'req-1',
      p_approval_step_id: 'step-1', p_decision: 'approved', p_note: null,
    }))
  })

})
