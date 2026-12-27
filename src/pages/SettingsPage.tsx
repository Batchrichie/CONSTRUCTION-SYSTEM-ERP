import { useState, type FormEvent } from 'react'
import { CalendarClock, Plus, ShieldCheck, UserRound, Users, XCircle } from 'lucide-react'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { useAuth } from '../contexts/AuthContext'
import Modal from '../components/Modal'

type Role = { id: string; code: string; name: string }
type Member = { user_id: string; role_id: string; status: string }
type Profile = { user_id: string; full_name: string | null }
type Rule = {
  id: string; approval_level: number; role_id: string; minimum_amount: number | string
  maximum_amount: number | string | null; effective_from: string; effective_to: string | null
  is_active: boolean; created_at: string
}
type Delegation = {
  id: string; delegator_user_id: string; delegate_user_id: string; starts_at: string
  ends_at: string; reason: string; is_active: boolean; revoked_at: string | null
}
type Tab = 'rules' | 'delegations'

const currency = (value: number | string, code = 'GHS') =>
  new Intl.NumberFormat('en-GH', { style: 'currency', currency: code, minimumFractionDigits: 2, maximumFractionDigits: 2 }).format(Number(value))
const shortId = (id: string) => id.slice(0, 8).toUpperCase()
const dateTime = (value: string) => new Intl.DateTimeFormat('en-GH', { dateStyle: 'medium', timeStyle: 'short' }).format(new Date(value))

export default function SettingsPage() {
  const { client, company, user, permissions } = useAuth()
  const qc = useQueryClient()
  const [tab, setTab] = useState<Tab>('rules')
  const [showRule, setShowRule] = useState(false)
  const [showDelegation, setShowDelegation] = useState(false)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const [ruleForm, setRuleForm] = useState({ approval_level: '1', role_id: '', minimum_amount: '0', maximum_amount: '', effective_from: new Date().toISOString().slice(0, 10), effective_to: '' })
  const [delegationForm, setDelegationForm] = useState({ delegator_user_id: user?.id ?? '', delegate_user_id: '', starts_at: '', ends_at: '', reason: '' })
  const canConfigure = permissions.includes('procurement.approval.configure')
  const canDelegate = permissions.includes('procurement.approval.delegate')

  const approverRolePermissionsQ = useQuery({
    queryKey: ['approval-eligible-role-permissions'],
    enabled: Boolean(client && canConfigure),
    queryFn: async () => {
      const { data, error } = await client!.from('role_permissions')
        .select('role_id,permissions!inner(code)').eq('permissions.code', 'procurement.approve')
      if (error) throw error
      return (data ?? []) as { role_id: string }[]
    },
  })
  const rolesQ = useQuery({
    queryKey: ['approval-configurable-roles', approverRolePermissionsQ.data?.map(r => r.role_id).join(',')],
    enabled: Boolean(client && canConfigure && approverRolePermissionsQ.isSuccess),
    queryFn: async () => {
      const ids = (approverRolePermissionsQ.data ?? []).map(r => r.role_id)
      if (!ids.length) return []
      const { data, error } = await client!.from('roles').select('id,code,name').in('id', ids).order('name')
      if (error) throw error
      return (data ?? []) as Role[]
    },
  })
  const rulesQ = useQuery({
    queryKey: ['purchase-approval-rules', company?.id],
    enabled: Boolean(client && company && permissions.includes('procurement.read')),
    queryFn: async () => {
      const { data, error } = await client!.from('purchase_approval_rules')
        .select('id,approval_level,role_id,minimum_amount,maximum_amount,effective_from,effective_to,is_active,created_at')
        .eq('company_id', company!.id).order('approval_level').order('minimum_amount')
      if (error) throw error
      return (data ?? []) as Rule[]
    },
  })
  const membersQ = useQuery({
    queryKey: ['approval-company-members', company?.id],
    enabled: Boolean(client && company && canDelegate),
    queryFn: async () => {
      const { data, error } = await client!.from('company_memberships')
        .select('user_id,role_id,status').eq('company_id', company!.id).eq('status', 'active')
      if (error) throw error
      return (data ?? []) as Member[]
    },
  })
  const profilesQ = useQuery({
    queryKey: ['approval-member-profiles', membersQ.data?.map(m => m.user_id).join(',')],
    enabled: Boolean(client && membersQ.data?.length),
    queryFn: async () => {
      const ids = (membersQ.data ?? []).map(m => m.user_id)
      const { data, error } = await client!.from('user_profiles').select('user_id,full_name').in('user_id', ids)
      if (error) throw error
      return (data ?? []) as Profile[]
    },
  })
  const delegationsQ = useQuery({
    queryKey: ['purchase-approval-delegations', company?.id],
    enabled: Boolean(client && company && (canDelegate || permissions.includes('procurement.read'))),
    queryFn: async () => {
      const { data, error } = await client!.from('purchase_approval_delegations')
        .select('id,delegator_user_id,delegate_user_id,starts_at,ends_at,reason,is_active,revoked_at')
        .eq('company_id', company!.id).order('created_at', { ascending: false })
      if (error) throw error
      return (data ?? []) as Delegation[]
    },
  })

  const roles = rolesQ.data ?? []
  const members = membersQ.data ?? []
  const profiles = profilesQ.data ?? []
  const rules = rulesQ.data ?? []
  const delegations = delegationsQ.data ?? []
  const profileName = (id: string) => profiles.find(p => p.user_id === id)?.full_name || `User ${shortId(id)}`
  const activeRules = rules.filter(r => r.is_active).length
  const activeDelegations = delegations.filter(d => d.is_active && !d.revoked_at && new Date(d.ends_at) > new Date()).length
  const roleName = (id: string) => roles.find(r => r.id === id)?.name ?? 'Unknown role'
  const memberOptions = members.map(m => ({ ...m, label: profileName(m.user_id) }))

  async function refresh() {
    await Promise.all([
      qc.invalidateQueries({ queryKey: ['purchase-approval-rules', company?.id] }),
      qc.invalidateQueries({ queryKey: ['purchase-approval-delegations', company?.id] }),
    ])
  }

  async function createRule(event: FormEvent) {
    event.preventDefault()
    if (!client || !company) return
    setBusy(true); setError('')
    try {
      const { error } = await client.rpc('create_purchase_approval_rule', {
        p_company_id: company.id, p_approval_level: Number(ruleForm.approval_level),
        p_role_id: ruleForm.role_id, p_minimum_amount: ruleForm.minimum_amount,
        p_maximum_amount: ruleForm.maximum_amount || null, p_effective_from: ruleForm.effective_from,
        p_effective_to: ruleForm.effective_to || null,
      })
      if (error) throw error
      setShowRule(false)
      await refresh()
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not create approval rule.') }
    finally { setBusy(false) }
  }

  async function deactivateRule(rule: Rule) {
    if (!client || !company || !window.confirm('Deactivate this approval rule? Existing records and audit history will be retained.')) return
    setBusy(true); setError('')
    try {
      const { error } = await client.rpc('deactivate_purchase_approval_rule', { p_company_id: company.id, p_rule_id: rule.id })
      if (error) throw error
      await refresh()
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not deactivate approval rule.') }
    finally { setBusy(false) }
  }

  async function createDelegation(event: FormEvent) {
    event.preventDefault()
    if (!client || !company) return
    setBusy(true); setError('')
    try {
      const { error } = await client.rpc('create_purchase_approval_delegation', {
        p_company_id: company.id, p_delegator_user_id: delegationForm.delegator_user_id,
        p_delegate_user_id: delegationForm.delegate_user_id,
        p_starts_at: new Date(delegationForm.starts_at).toISOString(),
        p_ends_at: new Date(delegationForm.ends_at).toISOString(), p_reason: delegationForm.reason.trim(),
      })
      if (error) throw error
      setShowDelegation(false)
      await refresh()
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not create delegation.') }
    finally { setBusy(false) }
  }

  async function revokeDelegation(delegation: Delegation) {
    if (!client || !company || !window.confirm('Revoke this delegation now? The delegation record will remain in the audit history.')) return
    setBusy(true); setError('')
    try {
      const { error } = await client.rpc('revoke_purchase_approval_delegation', { p_company_id: company.id, p_delegation_id: delegation.id })
      if (error) throw error
      await refresh()
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not revoke delegation.') }
    finally { setBusy(false) }
  }

  if (!canConfigure && !canDelegate) {
    return <div className="page-content"><div className="workspace-heading"><div><p className="eyebrow">ADMINISTRATION</p><h1>Settings</h1><p className="page-subtitle">Company configuration and system controls.</p></div></div><div className="form-alert error">You do not have permission to manage purchase approval policies or delegations.</div></div>
  }

  return (
    <div className="page-content">
      {showRule && <Modal title="New approval rule" description="Define a GHS approval band and the role responsible for this approval level. The upper limit is exclusive; leave it blank for no upper limit." eyebrow="SETTINGS · APPROVAL POLICY" onClose={() => !busy && setShowRule(false)} closeDisabled={busy}>
        <form className="data-form" onSubmit={createRule}>
          <label>Approval level<input type="number" min="1" max="10" step="1" required value={ruleForm.approval_level} onChange={e => setRuleForm(v => ({ ...v, approval_level: e.target.value }))}/></label>
          <label>Approver role<select required value={ruleForm.role_id} onChange={e => setRuleForm(v => ({ ...v, role_id: e.target.value }))}><option value="">Select role</option>{roles.map(r => <option key={r.id} value={r.id}>{r.name}</option>)}</select></label>
          <label>Minimum amount (GHS)<input type="number" min="0" step="0.0001" required value={ruleForm.minimum_amount} onChange={e => setRuleForm(v => ({ ...v, minimum_amount: e.target.value }))}/></label>
          <label>Maximum amount (GHS)<input type="number" min="0" step="0.0001" placeholder="No upper limit" value={ruleForm.maximum_amount} onChange={e => setRuleForm(v => ({ ...v, maximum_amount: e.target.value }))}/></label>
          <label>Effective from<input type="date" required value={ruleForm.effective_from} onChange={e => setRuleForm(v => ({ ...v, effective_from: e.target.value }))}/></label>
          <label>Effective to<input type="date" min={ruleForm.effective_from} value={ruleForm.effective_to} onChange={e => setRuleForm(v => ({ ...v, effective_to: e.target.value }))}/></label>
          {error && <div className="form-alert error form-wide">{error}</div>}
          <div className="form-actions form-wide"><button type="button" className="outline-button" onClick={() => setShowRule(false)} disabled={busy}>Cancel</button><button className="primary-button" disabled={busy}>{busy ? 'Saving…' : 'Save approval rule'}</button></div>
        </form>
      </Modal>}
      {showDelegation && <Modal title="New approval delegation" description="Delegate an existing approver's authority for a defined period. Delegation does not expand the original approver's authority." eyebrow="SETTINGS · DELEGATED AUTHORITY" onClose={() => !busy && setShowDelegation(false)} closeDisabled={busy}>
        <form className="data-form" onSubmit={createDelegation}>
          <label>Delegating approver<select required value={delegationForm.delegator_user_id} onChange={e => setDelegationForm(v => ({ ...v, delegator_user_id: e.target.value }))}><option value="">Select member</option>{memberOptions.map(m => <option key={m.user_id} value={m.user_id}>{m.label}</option>)}</select></label>
          <label>Delegate<select required value={delegationForm.delegate_user_id} onChange={e => setDelegationForm(v => ({ ...v, delegate_user_id: e.target.value }))}><option value="">Select member</option>{memberOptions.filter(m => m.user_id !== delegationForm.delegator_user_id).map(m => <option key={m.user_id} value={m.user_id}>{m.label}</option>)}</select></label>
          <label>Starts at<input type="datetime-local" required value={delegationForm.starts_at} onChange={e => setDelegationForm(v => ({ ...v, starts_at: e.target.value }))}/></label>
          <label>Ends at<input type="datetime-local" required min={delegationForm.starts_at} value={delegationForm.ends_at} onChange={e => setDelegationForm(v => ({ ...v, ends_at: e.target.value }))}/></label>
          <label className="form-wide">Reason<textarea required minLength={3} maxLength={500} rows={3} value={delegationForm.reason} onChange={e => setDelegationForm(v => ({ ...v, reason: e.target.value }))}/></label>
          {error && <div className="form-alert error form-wide">{error}</div>}
          <div className="form-actions form-wide"><button type="button" className="outline-button" onClick={() => setShowDelegation(false)} disabled={busy}>Cancel</button><button className="primary-button" disabled={busy}>{busy ? 'Saving…' : 'Create delegation'}</button></div>
        </form>
      </Modal>}
      <div className="workspace-heading">
        <div><p className="eyebrow">ADMINISTRATION · COMPANY CONTROLS</p><h1>Settings</h1><p className="page-subtitle">Configure purchase approval limits and temporary delegated authority.</p></div>
      </div>
      <div className="stat-strip">
        <div><span>Approval rules</span><strong>{rules.length}</strong></div>
        <div><span>Active rules</span><strong>{activeRules}</strong></div>
        <div><span>Delegations</span><strong>{delegations.length}</strong></div>
        <div><span>Currently active</span><strong>{activeDelegations}</strong></div>
      </div>
      <section className="data-panel">
        <div className="list-toolbar">
          <div className="filter-tabs" role="tablist" aria-label="Approval settings">
            <button role="tab" aria-selected={tab === 'rules'} className={tab === 'rules' ? 'selected' : ''} onClick={() => setTab('rules')}><ShieldCheck size={13}/> Approval rules</button>
            <button role="tab" aria-selected={tab === 'delegations'} className={tab === 'delegations' ? 'selected' : ''} onClick={() => setTab('delegations')}><Users size={13}/> Delegations</button>
          </div>
          {tab === 'rules' && canConfigure && <button className="primary-button" onClick={() => { setError(''); setRuleForm(v => ({ ...v, role_id: roles.find(r => r.code === 'owner')?.id ?? roles[0]?.id ?? '' })); setShowRule(true) }}><Plus size={14}/> Add rule</button>}
          {tab === 'delegations' && canDelegate && <button className="primary-button" onClick={() => { setError(''); setDelegationForm(v => ({ ...v, delegator_user_id: user?.id ?? '' })); setShowDelegation(true) }}><Plus size={14}/> Add delegation</button>}
        </div>
        {error && !showRule && !showDelegation && <div className="form-alert error">{error}</div>}
        {tab === 'rules' ? (
          rulesQ.isLoading ? <div className="table-empty">Loading approval rules…</div> : rulesQ.error ? <div className="table-empty error-text">{(rulesQ.error as Error).message}</div> : rules.length === 0 ? <div className="table-empty"><ShieldCheck size={24}/><strong>No approval rules configured</strong><span>Add an effective-dated amount band to prepare the approval policy. The current requisition approval workflow remains unchanged.</span></div> : (
            <div className="table-scroll"><table className="data-table"><thead><tr><th>Level</th><th>Approver role</th><th className="numeric">Minimum</th><th className="numeric">Maximum</th><th>Effective period</th><th>Status</th><th></th></tr></thead><tbody>
              {rules.map(rule => <tr key={rule.id}><td><strong>Level {rule.approval_level}</strong></td><td>{roleName(rule.role_id)}</td><td className="numeric">{currency(rule.minimum_amount)}</td><td className="numeric">{rule.maximum_amount == null ? 'No limit' : currency(rule.maximum_amount)}</td><td>{rule.effective_from} – {rule.effective_to ?? 'Ongoing'}</td><td><span className={rule.is_active ? 'status-active' : 'status-inactive'}>{rule.is_active ? 'Active' : 'Inactive'}</span></td><td>{rule.is_active && canConfigure && <button className="text-button danger-button" disabled={busy} onClick={() => void deactivateRule(rule)}><XCircle size={13}/> Deactivate</button>}</td></tr>)}
            </tbody></table></div>
          )
        ) : (
          delegationsQ.isLoading || membersQ.isLoading ? <div className="table-empty">Loading delegations…</div> : delegationsQ.error ? <div className="table-empty error-text">{(delegationsQ.error as Error).message}</div> : delegations.length === 0 ? <div className="table-empty"><UserRound size={24}/><strong>No delegations recorded</strong><span>Temporary approval coverage and its audit history will appear here.</span></div> : (
            <div className="table-scroll"><table className="data-table"><thead><tr><th>Delegating approver</th><th>Delegate</th><th>Period</th><th>Reason</th><th>Status</th><th></th></tr></thead><tbody>
              {delegations.map(d => <tr key={d.id}><td>{profileName(d.delegator_user_id)}</td><td>{profileName(d.delegate_user_id)}</td><td>{dateTime(d.starts_at)}<small>to {dateTime(d.ends_at)}</small></td><td>{d.reason}</td><td><span className={d.is_active && !d.revoked_at ? 'status-active' : 'status-inactive'}>{d.revoked_at ? 'Revoked' : d.is_active ? 'Active / scheduled' : 'Inactive'}</span></td><td>{d.is_active && !d.revoked_at && canDelegate && <button className="text-button danger-button" disabled={busy} onClick={() => void revokeDelegation(d)}><XCircle size={13}/> Revoke</button>}</td></tr>)}
            </tbody></table></div>
          )
        )}
      </section>
      <p className="page-footnote"><CalendarClock size={14}/> GHS amount bands use a minimum-inclusive, maximum-exclusive range. Changes are permission-checked and recorded in the audit log. Sequential requisition routing is not active in this phase.</p>
    </div>
  )
}
