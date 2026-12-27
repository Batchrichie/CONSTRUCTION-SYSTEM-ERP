import { useMemo, useState, type FormEvent } from 'react'
import { Check, ClipboardList, Clock3, Plus, Search, Send, X, XCircle } from 'lucide-react'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { useAuth } from '../contexts/AuthContext'
import Modal from '../components/Modal'

type Status = 'draft' | 'submitted' | 'approved' | 'rejected' | 'cancelled'
type Project = { id: string; project_code: string; name: string; status: string; currency_code: string }
type CostCode = { id: string; code: string; name: string; is_active: boolean }
type Requisition = {
  id: string; requisition_number: string; project_id: string; requested_by: string
  needed_by: string | null; priority: 'low' | 'normal' | 'high' | 'urgent'
  purpose: string; status: Status; created_at: string; estimated_total: number | string; line_count: number
  submitted_by?: string | null; submitted_at?: string | null; decided_by?: string | null
  decided_at?: string | null; decision_note?: string | null
}
type RequisitionLine = {
  id?: string; line_number?: number; description: string; unit: string
  quantity: number | string; estimated_unit_cost: number | string
  estimated_line_total?: number | string; cost_code_id: string | null; notes: string | null
}
type History = { id: string; from_status: string | null; to_status: string; note: string | null; changed_by: string | null; changed_at: string }
type ApprovalStep = { id: string; approval_level: number; required_role_id: string; decision: 'pending' | 'approved' | 'rejected' | 'skipped'; acted_by: string | null; delegated_from: string | null; delegation_id: string | null; decision_note: string | null; decided_at: string | null }
type ApprovalEvent = { id: string; approval_level: number; decision: string; actor_user_id: string; delegated_from: string | null; decision_note: string | null; decided_at: string }
type ApprovalRole = { id: string; code: string; name: string }
type MyDelegation = { id: string; starts_at: string; ends_at: string; revoked_at: string | null; is_active: boolean }
type FormLine = { description: string; unit: string; quantity: string; estimated_unit_cost: string; cost_code_id: string; notes: string }

const blankLine = (): FormLine => ({ description: '', unit: 'item', quantity: '1', estimated_unit_cost: '', cost_code_id: '', notes: '' })
const label = (value: string) => value.replaceAll('_', ' ').replace(/\b\w/g, c => c.toUpperCase())
const money = (value: number | string, currency = 'GHS') => new Intl.NumberFormat('en-GH', { style: 'currency', currency, minimumFractionDigits: 2, maximumFractionDigits: 2 }).format(Number(value || 0))
const date = (value: string | null) => value ? new Intl.DateTimeFormat('en-GH', { dateStyle: 'medium' }).format(new Date(value + (value.length === 10 ? 'T00:00:00' : ''))) : '—'

export default function ProcurementPage() {
  const { client, company, user, permissions } = useAuth()
  const qc = useQueryClient()
  const [search, setSearch] = useState('')
  const [statusFilter, setStatusFilter] = useState<'all' | Status>('all')
  const [selectedId, setSelectedId] = useState<string | null>(null)
  const [editingId, setEditingId] = useState<string | null>(null)
  const [showEditor, setShowEditor] = useState(false)
  const [showReject, setShowReject] = useState(false)
  const [rejectNote, setRejectNote] = useState('')
  const [form, setForm] = useState({ project_id: '', needed_by: '', priority: 'normal' as 'low' | 'normal' | 'high' | 'urgent', purpose: '', lines: [blankLine()] })
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const canManage = permissions.includes('procurement.manage')
  const canApprove = permissions.includes('procurement.approve')

  const projectsQ = useQuery({
    queryKey: ['procurement-projects', company?.id],
    enabled: Boolean(client && company),
    queryFn: async () => {
      const { data, error } = await client!.from('projects').select('id,project_code,name,status,currency_code')
        .eq('company_id', company!.id).not('status', 'in', '(cancelled,completed)').order('project_code')
      if (error) throw error
      return (data ?? []) as Project[]
    },
  })
  const codesQ = useQuery({
    queryKey: ['procurement-cost-codes', company?.id],
    enabled: Boolean(client && company),
    queryFn: async () => {
      const { data, error } = await client!.from('cost_codes').select('id,code,name,is_active')
        .eq('company_id', company!.id).eq('is_active', true).order('code')
      if (error) throw error
      return (data ?? []) as CostCode[]
    },
  })
  const requestsQ = useQuery({
    queryKey: ['purchase-requisitions', company?.id],
    enabled: Boolean(client && company),
    queryFn: async () => {
      const { data, error } = await client!.from('purchase_requisition_totals').select('*')
        .eq('company_id', company!.id).order('created_at', { ascending: false })
      if (error) throw error
      return (data ?? []) as Requisition[]
    },
  })
  const selected = requestsQ.data?.find(item => item.id === selectedId) ?? null
  const linesQ = useQuery({
    queryKey: ['purchase-requisition-lines', company?.id, selectedId],
    enabled: Boolean(client && company && selectedId),
    queryFn: async () => {
      const { data, error } = await client!.from('purchase_requisition_items')
        .select('id,line_number,description,unit,quantity,estimated_unit_cost,estimated_line_total,cost_code_id,notes')
        .eq('company_id', company!.id).eq('requisition_id', selectedId!).order('line_number')
      if (error) throw error
      return (data ?? []) as RequisitionLine[]
    },
  })
  const historyQ = useQuery({
    queryKey: ['purchase-requisition-history', company?.id, selectedId],
    enabled: Boolean(client && company && selectedId),
    queryFn: async () => {
      const { data, error } = await client!.from('purchase_requisition_status_history')
        .select('id,from_status,to_status,note,changed_by,changed_at')
        .eq('company_id', company!.id).eq('requisition_id', selectedId!).order('changed_at', { ascending: false })
      if (error) throw error
      return (data ?? []) as History[]
    },
  })

  const approvalStepsQ = useQuery({
    queryKey: ['purchase-requisition-approval-steps', company?.id, selectedId],
    enabled: Boolean(client && company && selectedId),
    queryFn: async () => {
      const { data, error } = await client!.from('purchase_requisition_approval_steps')
        .select('id,approval_level,required_role_id,decision,acted_by,delegated_from,delegation_id,decision_note,decided_at')
        .eq('company_id', company!.id).eq('requisition_id', selectedId!).order('approval_level')
      if (error) throw error
      return (data ?? []) as ApprovalStep[]
    },
  })
  const approvalRolesQ = useQuery({
    queryKey: ['purchase-requisition-approval-roles', approvalStepsQ.data?.map(step => step.required_role_id).join(',')],
    enabled: Boolean(client && approvalStepsQ.isSuccess && approvalStepsQ.data?.length),
    queryFn: async () => {
      const ids = [...new Set((approvalStepsQ.data ?? []).map(step => step.required_role_id))]
      const { data, error } = await client!.from('roles').select('id,code,name').in('id', ids)
      if (error) throw error
      return (data ?? []) as ApprovalRole[]
    },
  })
  const approvalHistoryQ = useQuery({
    queryKey: ['purchase-requisition-approval-history', company?.id, selectedId],
    enabled: Boolean(client && company && selectedId),
    queryFn: async () => {
      const { data, error } = await client!.from('purchase_requisition_approval_step_history')
        .select('id,approval_level,decision,actor_user_id,delegated_from,decision_note,decided_at')
        .eq('company_id', company!.id).eq('requisition_id', selectedId!).order('decided_at', { ascending: false })
      if (error) throw error
      return (data ?? []) as ApprovalEvent[]
    },
  })

  const myDelegationsQ = useQuery({
    queryKey: ['my-active-purchase-approval-delegations', company?.id, user?.id],
    enabled: Boolean(client && company && user),
    queryFn: async () => {
      const { data, error } = await client!.from('purchase_approval_delegations')
        .select('id,starts_at,ends_at,revoked_at,is_active')
        .eq('company_id', company!.id).eq('delegate_user_id', user!.id).eq('is_active', true)
      if (error) throw error
      return (data ?? []) as MyDelegation[]
    },
  })
  const canActOnApproval = canApprove || (myDelegationsQ.data ?? []).some(d => d.is_active && !d.revoked_at && Date.now() >= new Date(d.starts_at).getTime() && Date.now() < new Date(d.ends_at).getTime())

  const projects = useMemo(() => projectsQ.data ?? [], [projectsQ.data])
  const costCodes = useMemo(() => codesQ.data ?? [], [codesQ.data])
  const requests = useMemo(() => requestsQ.data ?? [], [requestsQ.data])
  const filtered = useMemo(() => requests.filter(item => {
    const project = projects.find(p => p.id === item.project_id)
    const q = search.trim().toLowerCase()
    const matches = !q || [item.requisition_number, item.purpose, project?.project_code ?? '', project?.name ?? '', item.status].some(v => v.toLowerCase().includes(q))
    return matches && (statusFilter === 'all' || item.status === statusFilter)
  }), [requests, projects, search, statusFilter])
  const stats = useMemo(() => ({
    draft: requests.filter(r => r.status === 'draft').length,
    submitted: requests.filter(r => r.status === 'submitted').length,
    approved: requests.filter(r => r.status === 'approved').length,
    estimate: requests.filter(r => r.status !== 'rejected' && r.status !== 'cancelled').reduce((sum, r) => sum + Number(r.estimated_total || 0), 0),
  }), [requests])

  function openCreate() {
    setEditingId(null)
    setSelectedId(null)
    setForm({ project_id: projects[0]?.id ?? '', needed_by: '', priority: 'normal', purpose: '', lines: [blankLine()] })
    setError('')
    setShowEditor(true)
  }
  async function openEdit(item: Requisition) {
    if (!client || !company) return
    setBusy(true)
    setError('')
    try {
      const { data, error } = await client.from('purchase_requisition_items')
        .select('description,unit,quantity,estimated_unit_cost,cost_code_id,notes')
        .eq('company_id', company.id).eq('requisition_id', item.id).order('line_number')
      if (error) throw error
      setEditingId(item.id)
      setForm({
        project_id: item.project_id, needed_by: item.needed_by ?? '', priority: item.priority,
        purpose: item.purpose,
        lines: (data ?? []).map(line => ({
          description: line.description, unit: line.unit, quantity: String(line.quantity),
          estimated_unit_cost: String(line.estimated_unit_cost), cost_code_id: line.cost_code_id ?? '', notes: line.notes ?? '',
        })),
      })
      setSelectedId(null)
      setShowEditor(true)
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : 'Could not load requisition.')
    } finally { setBusy(false) }
  }
  function updateLine(index: number, patch: Partial<FormLine>) {
    setForm(current => ({ ...current, lines: current.lines.map((line, i) => i === index ? { ...line, ...patch } : line) }))
  }
  async function saveDraft(event: FormEvent) {
    event.preventDefault()
    if (!client || !company || !user) return
    if (!form.project_id) { setError('Select the project this purchase supports.'); return }
    if (form.lines.length === 0 || form.lines.some(line => !line.description.trim() || !line.quantity || Number(line.quantity) <= 0 || !line.estimated_unit_cost || Number(line.estimated_unit_cost) < 0)) {
      setError('Enter a description, positive quantity and estimated unit cost for every line.'); return
    }
    if (form.lines.some(line => !/^\d+(\.\d{1,4})?$/.test(line.quantity) || !/^\d+(\.\d{1,4})?$/.test(line.estimated_unit_cost))) {
      setError('Quantities and unit costs must not exceed four decimal places.'); return
    }
    setBusy(true); setError('')
    try {
      const { data, error } = await client.rpc('save_purchase_requisition_draft', {
        p_company_id: company.id, p_requisition_id: editingId, p_project_id: form.project_id,
        p_needed_by: form.needed_by || null, p_priority: form.priority, p_purpose: form.purpose.trim(),
        p_lines: form.lines.map(line => ({
          description: line.description.trim(), unit: line.unit.trim() || 'item', quantity: line.quantity,
          estimated_unit_cost: line.estimated_unit_cost, cost_code_id: line.cost_code_id || null, notes: line.notes.trim() || null,
        })),
      })
      if (error) throw error
      await qc.invalidateQueries({ queryKey: ['purchase-requisitions', company.id] })
      setShowEditor(false)
      setSelectedId(data as string)
      setEditingId(null)
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : 'Could not save requisition.')
    } finally { setBusy(false) }
  }
  async function submit(item: Requisition) {
    if (!client || !company) return
    setBusy(true); setError('')
    try {
      const { error } = await client.rpc('submit_purchase_requisition', { p_company_id: company.id, p_requisition_id: item.id })
      if (error) throw error
      await qc.invalidateQueries({ queryKey: ['purchase-requisitions', company.id] })
      await qc.invalidateQueries({ queryKey: ['purchase-requisition-approval-steps', company.id, item.id] })
      setSelectedId(item.id)
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not submit requisition.') }
    finally { setBusy(false) }
  }
  async function decide(item: Requisition, decision: 'approved' | 'rejected', note: string | null = null) {
    if (!client || !company) return
    setBusy(true); setError('')
    try {
      const approvalSteps = approvalStepsQ.data ?? []
      const currentStep = approvalSteps.find(step => step.decision === 'pending')
      const rpc = currentStep
        ? await client.rpc('decide_purchase_requisition_step', {
            p_company_id: company.id, p_requisition_id: item.id,
            p_approval_step_id: currentStep.id, p_decision: decision, p_note: note,
          })
        : await client.rpc('decide_purchase_requisition', {
            p_company_id: company.id, p_requisition_id: item.id, p_decision: decision, p_note: note,
          })
      const { error } = rpc
      if (error) throw error
      await qc.invalidateQueries({ queryKey: ['purchase-requisitions', company.id] })
      await qc.invalidateQueries({ queryKey: ['purchase-requisition-history', company.id, item.id] })
      await qc.invalidateQueries({ queryKey: ['purchase-requisition-approval-steps', company.id, item.id] })
      await qc.invalidateQueries({ queryKey: ['purchase-requisition-approval-history', company.id, item.id] })
      setSelectedId(item.id)
      setShowReject(false); setRejectNote('')
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not update requisition.') }
    finally { setBusy(false) }
  }
  async function reject(event: FormEvent) {
    event.preventDefault()
    if (!selected) return
    if (!rejectNote.trim()) { setError('Enter a reason for rejecting this requisition.'); return }
    await decide(selected, 'rejected', rejectNote.trim())
  }

  const selectedProject = selected ? projects.find(p => p.id === selected.project_id) : null

  return (
    <div className="page-content">
      {showEditor && <Modal title={editingId ? 'Edit purchase requisition' : 'New purchase requisition'}
        description="Capture the site requirement and estimated cost. Saving keeps this as a draft; it does not place an order or post an accounting entry."
        eyebrow="PROCUREMENT · REQUISITION" size="large" onClose={() => setShowEditor(false)} closeDisabled={busy}>
        <form className="data-form" onSubmit={saveDraft}>
          <label>Project<select required value={form.project_id} onChange={e => setForm({ ...form, project_id: e.target.value })}>
            <option value="">Select project</option>{projects.map(p => <option key={p.id} value={p.id}>{p.project_code} · {p.name}</option>)}
          </select></label>
          <label>Required by<input type="date" min={new Date().toISOString().slice(0,10)} value={form.needed_by} onChange={e => setForm({ ...form, needed_by: e.target.value })}/></label>
          <label>Priority<select value={form.priority} onChange={e => setForm({ ...form, priority: e.target.value as typeof form.priority })}>
            {(['low','normal','high','urgent'] as const).map(p => <option key={p} value={p}>{label(p)}</option>)}
          </select></label>
          <label className="form-wide">Purpose / justification<textarea required minLength={3} maxLength={1000} rows={3} value={form.purpose} onChange={e => setForm({ ...form, purpose: e.target.value })} placeholder="Explain what the site needs and why it is required."/></label>
          <div className="form-wide">
            <div className="panel-heading"><div><h2>Requested items or services</h2><p>Provide quantity and estimated unit cost for each line.</p></div>
              <button type="button" className="outline-button" onClick={() => setForm(current => ({ ...current, lines: [...current.lines, blankLine()] }))} disabled={form.lines.length >= 100}><Plus size={13}/> Add line</button>
            </div>
            <div className="table-scroll"><table className="data-table requisition-lines" style={{ minWidth: 760 }}>
              <thead><tr><th>Description</th><th>Unit</th><th>Qty</th><th>Est. unit cost (GHS)</th><th>Cost code</th><th></th></tr></thead>
              <tbody>{form.lines.map((line,index) => <tr key={index}>
                <td><input aria-label="Item description" required maxLength={500} value={line.description} onChange={e => updateLine(index,{description:e.target.value})}/></td>
                <td><input aria-label="Unit" maxLength={30} value={line.unit} onChange={e => updateLine(index,{unit:e.target.value})}/></td>
                <td><input aria-label="Quantity" required inputMode="decimal" value={line.quantity} onChange={e => updateLine(index,{quantity:e.target.value})}/></td>
                <td><input aria-label="Estimated unit cost" required inputMode="decimal" value={line.estimated_unit_cost} onChange={e => updateLine(index,{estimated_unit_cost:e.target.value})}/></td>
                <td><select aria-label="Cost code" value={line.cost_code_id} onChange={e => updateLine(index,{cost_code_id:e.target.value})}><option value="">Unassigned</option>{costCodes.map(c => <option key={c.id} value={c.id}>{c.code} · {c.name}</option>)}</select></td>
                <td><button type="button" className="text-button" aria-label="Remove line" disabled={form.lines.length===1} onClick={() => setForm(current => ({...current,lines:current.lines.filter((_,i)=>i!==index)}))}><X size={14}/></button></td>
              </tr>)}</tbody>
            </table></div>
          </div>
          {error && <div className="form-alert error form-wide" role="alert">{error}</div>}
          <div className="form-actions form-wide"><button type="button" className="outline-button" onClick={() => setShowEditor(false)} disabled={busy}>Cancel</button><button className="primary-button" disabled={busy}>{busy ? 'Saving…' : 'Save draft'}</button></div>
        </form>
      </Modal>}
      {showReject && selected && <Modal title="Reject purchase requisition" description="A rejection reason is required and will be retained in the approval history." eyebrow={selected.requisition_number} onClose={() => setShowReject(false)} closeDisabled={busy}>
        <form className="data-form" onSubmit={reject}>
          <label className="form-wide">Reason<textarea required minLength={3} maxLength={1000} rows={4} value={rejectNote} onChange={e => setRejectNote(e.target.value)} /></label>
          {error && <div className="form-alert error form-wide" role="alert">{error}</div>}
          <div className="form-actions form-wide"><button type="button" className="outline-button" onClick={() => setShowReject(false)} disabled={busy}>Cancel</button><button className="primary-button" disabled={busy}>{busy ? 'Rejecting…' : 'Reject requisition'}</button></div>
        </form>
      </Modal>}

      <div className="workspace-heading">
        <div><p className="eyebrow">OPERATIONS · PROCUREMENT</p><h1>Purchase Requisitions</h1><p className="page-subtitle">Capture site purchasing needs and route them for approval before ordering.</p></div>
        {canManage && <button className="primary-button" onClick={openCreate}><Plus size={14}/> New requisition</button>}
      </div>
      <div className="stat-strip">
        <div><span>Draft requisitions</span><strong>{stats.draft}</strong></div>
        <div><span>Awaiting approval</span><strong>{stats.submitted}</strong></div>
        <div><span>Approved</span><strong>{stats.approved}</strong></div>
        <div><span>Estimated requisition value · GHS</span><strong>{money(stats.estimate)}</strong></div>
      </div>
      <section className="data-panel">
        <div className="panel-heading"><div><h2>Requisition register</h2><p>Drafts, approvals and decisions for this company.</p></div><button className="text-button" onClick={() => void requestsQ.refetch()}>Refresh</button></div>
        <div className="list-toolbar">
          <div className="filter-tabs" role="group" aria-label="Filter requisitions">
            {(['all','draft','submitted','approved','rejected'] as const).map(status => <button key={status} className={statusFilter===status?'selected':''} onClick={() => setStatusFilter(status)}>{label(status)}</button>)}
          </div>
          <label className="search-box"><Search size={14}/><input aria-label="Search requisitions" placeholder="Search requisitions…" value={search} onChange={e => setSearch(e.target.value)}/></label>
        </div>
        {requestsQ.error && <div className="form-alert error" role="alert">{(requestsQ.error as Error).message}</div>}
        {error && !showEditor && !showReject && <div className="form-alert error" role="alert">{error}</div>}
        {requestsQ.isLoading ? <div className="empty-state">Loading requisitions…</div> : filtered.length===0 ? <div className="empty-state"><div className="empty-icon"><ClipboardList size={20}/></div><strong>No purchase requisitions found</strong><p>Create a draft for a project requirement, then submit it for approval.</p>{canManage && <button className="outline-button" onClick={openCreate}>Create requisition</button>}</div> :
          <div className="table-scroll"><table className="data-table">
            <thead><tr><th>Requisition</th><th>Project</th><th>Required by</th><th>Priority</th><th>Estimated total</th><th>Status</th><th>Action</th></tr></thead>
            <tbody>{filtered.map(item => {
              const project=projects.find(p=>p.id===item.project_id)
              return <tr key={item.id} onClick={() => setSelectedId(item.id)} style={{ cursor:'pointer', background:selectedId===item.id?'#fbf7f1':undefined }}>
                <td><strong>{item.requisition_number}</strong><small>{date(item.created_at)}</small></td>
                <td><strong>{project?.project_code ?? '—'}</strong><small>{project?.name ?? 'Project'}</small></td>
                <td>{date(item.needed_by)}</td><td>{label(item.priority)}</td>
                <td>{money(item.estimated_total, project?.currency_code ?? company?.base_currency ?? 'GHS')}</td>
                <td><span className="status-pill">{label(item.status)}</span></td>
                <td><button className="text-button" onClick={e => { e.stopPropagation(); setSelectedId(item.id) }}>View</button></td>
              </tr>
            })}</tbody>
          </table></div>}
      </section>

      {selected && <section className="data-panel">
        <div className="panel-heading"><div><p className="eyebrow">REQUISITION DETAIL</p><h2>{selected.requisition_number}</h2><p>{selectedProject?.project_code} · {selectedProject?.name} · {label(selected.priority)} priority</p></div>
          <div style={{display:'flex',gap:8,flexWrap:'wrap'}}>
            {selected.status==='draft' && canManage && <><button className="outline-button" onClick={() => void openEdit(selected)}>Edit draft</button><button className="primary-button" disabled={busy} onClick={() => void submit(selected)}><Send size={13}/> Submit for approval</button></>}
            {selected.status==='submitted' && canActOnApproval && <><button className="outline-button" disabled={busy || approvalStepsQ.isLoading || Boolean(approvalStepsQ.error)} onClick={() => {setError('');setRejectNote('');setShowReject(true)}}><XCircle size={13}/> Reject</button><button className="primary-button" disabled={busy || approvalStepsQ.isLoading || Boolean(approvalStepsQ.error) || selected.requested_by===user?.id} title={selected.requested_by===user?.id?'You cannot approve your own requisition':''} onClick={() => void decide(selected,'approved')}><Check size={13}/> Approve</button></>}
          </div>
        </div>
        <p style={{fontSize:12,color:'#647286',lineHeight:1.6}}>{selected.purpose}</p>
        {selected.decision_note && <div className="build-notice"><div className="notice-mark">i</div><div><strong>Decision note</strong><p>{selected.decision_note}</p></div></div>}
        {approvalStepsQ.data && approvalStepsQ.data.length > 0 && <section className="approval-routing" aria-label="Approval routing">
          <div className="panel-heading" style={{marginTop:16}}><div><h2>Sequential approval routing</h2><p>Each level must be completed in order. Delegated decisions are recorded against the delegator.</p></div></div>
          <div className="table-scroll"><table className="data-table">
            <thead><tr><th>Level</th><th>Required role</th><th>Status</th><th>Decision / delegation</th></tr></thead>
            <tbody>{approvalStepsQ.data.map(step => {
              const role = approvalRolesQ.data?.find(item => item.id === step.required_role_id)
              const event = approvalHistoryQ.data?.find(item => item.approval_level === step.approval_level)
              return <tr key={step.id}>
                <td><strong>Level {step.approval_level}</strong></td>
                <td>{role?.name ?? role?.code ?? 'Approver role'}</td>
                <td><span className="status-pill">{label(step.decision)}</span></td>
                <td>{event ? <><span>{date(event.decided_at)}</span>{event.delegated_from && <small>Delegated authority · {event.delegated_from.slice(0,8)}</small>}{event.decision_note && <small>{event.decision_note}</small>}</> : 'Awaiting this level'}</td>
              </tr>
            })}</tbody>
          </table></div>
        </section>}
        {approvalStepsQ.error && <div className="form-alert error" role="alert">{(approvalStepsQ.error as Error).message}</div>}
        <div className="table-scroll"><table className="data-table">
          <thead><tr><th>Item / service</th><th>Cost code</th><th>Qty</th><th>Unit cost</th><th>Estimated total</th></tr></thead>
          <tbody>{(linesQ.data ?? []).map(line => <tr key={line.id}><td><strong>{line.description}</strong><small>{line.notes ?? ''}</small></td><td>{costCodes.find(c=>c.id===line.cost_code_id)?.code ?? '—'}</td><td>{line.quantity} {line.unit}</td><td>{money(line.estimated_unit_cost,selectedProject?.currency_code ?? 'GHS')}</td><td>{money(line.estimated_line_total ?? Number(line.quantity)*Number(line.estimated_unit_cost),selectedProject?.currency_code ?? 'GHS')}</td></tr>)}</tbody>
        </table></div>
        <div className="panel-heading" style={{marginTop:20}}><div><h2><Clock3 size={14}/> Approval history</h2><p>Recorded lifecycle events and decision notes.</p></div></div>
        {historyQ.isLoading ? <p>Loading history…</p> : <div>{(historyQ.data ?? []).map(h => <div key={h.id} style={{borderTop:'1px solid #edf0f3',padding:'10px 0',fontSize:11,color:'#657386'}}><strong style={{color:'#2b394d'}}>{label(h.to_status)}</strong> · {date(h.changed_at)}<p style={{margin:'4px 0 0'}}>{h.note ?? '—'}</p></div>)}</div>}
      </section>}
    </div>
  )
}
