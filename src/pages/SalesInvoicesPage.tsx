import { useMemo, useState, type FormEvent } from "react";
import { useLocation } from "react-router-dom";
import { FileText, Plus, Search, X } from "lucide-react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useAuth } from "../contexts/AuthContext";
import Modal from "../components/Modal";
import ReceivablesReconciliationPanel from "./ReceivablesReconciliationPanel";

type Customer = { id: string; legal_name: string; trading_name: string | null };
type Project = { id: string; name: string; project_code: string; customer_party_id: string | null; currency_code: string };
type Invoice = { invoice_id: string; invoice_number: string; customer_party_id: string; project_id: string | null; title: string; invoice_date: string; due_date: string | null; currency_code: string; status: "draft" | "issued" | "cancelled"; subtotal: number; discount_amount: number; tax_amount: number; total_amount: number };
type InvoiceLine = { id: string; line_number: number; description: string; unit: string; quantity: number; unit_rate: number; line_total: number };
const blank = { customer_party_id: "", project_id: "", title: "", invoice_date: new Date().toISOString().slice(0,10), due_date: "", currency_code: "GHS", description: "", unit: "item", quantity: "1", unit_rate: "0", discount_amount: "0", tax_amount: "0" };
const money = (value: number, currency: string) => new Intl.NumberFormat("en-GH", { style: "currency", currency, minimumFractionDigits: 2 }).format(Number(value || 0));

export default function SalesInvoicesPage() {
  const { client, company, permissions, roleCode } = useAuth();
  const location = useLocation();
  const qc = useQueryClient();
  const canManage = Boolean(permissions?.includes("sales_invoices.manage") || ["owner", "admin", "accountant"].includes(roleCode ?? ""));
  const canIssue = Boolean(permissions?.includes("sales_invoices.issue") || ["owner", "admin", "accountant"].includes(roleCode ?? ""));
  const canCancel = Boolean(permissions?.includes("sales_invoices.cancel") || ["owner", "admin", "accountant"].includes(roleCode ?? ""));
  const [search, setSearch] = useState("");
  const [statusFilter, setStatusFilter] = useState<"all" | "draft" | "issued" | "cancelled">("all");
  const [showCreate, setShowCreate] = useState(false);
  const [showCancel, setShowCancel] = useState(false);
  const [showAddLine, setShowAddLine] = useState(false);
  const [cancelReason, setCancelReason] = useState("");
  const [notice, setNotice] = useState("");
  const [selectedId, setSelectedId] = useState<string | null>(() => {
    const state = location.state as { createdInvoiceId?: string } | null;
    return state?.createdInvoiceId ?? null;
  });
  const [form, setForm] = useState(blank);
  const [line, setLine] = useState({ description: "", unit: "item", quantity: "1", unit_rate: "0" });
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);

  const customersQ = useQuery({ queryKey: ["sales-invoice-customers", company?.id], enabled: Boolean(client && company && canManage), queryFn: async () => {
    const { data, error } = await client!.from("business_parties").select("id,legal_name,trading_name").eq("company_id", company!.id).eq("is_customer", true).eq("status", "active").order("legal_name");
    if (error) throw error; return (data ?? []) as Customer[];
  }});
  const projectsQ = useQuery({ queryKey: ["sales-invoice-projects", company?.id], enabled: Boolean(client && company && canManage), queryFn: async () => {
    const { data, error } = await client!.from("projects").select("id,name,project_code,customer_party_id,currency_code").eq("company_id", company!.id).order("name");
    if (error) throw error; return (data ?? []) as Project[];
  }});
  const invoicesQ = useQuery({ queryKey: ["sales-invoices", company?.id], enabled: Boolean(client && company), queryFn: async () => {
    const { data, error } = await client!.from("sales_invoice_totals").select("*").eq("company_id", company!.id).order("invoice_date", { ascending: false });
    if (error) throw error; return (data ?? []) as Invoice[];
  }});
  const invoices = useMemo(() => invoicesQ.data ?? [], [invoicesQ.data]);
  const customers = useMemo(() => customersQ.data ?? [], [customersQ.data]);
  const projects = useMemo(() => projectsQ.data ?? [], [projectsQ.data]);
  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    return invoices.filter((invoice) => (statusFilter === "all" || invoice.status === statusFilter) && [invoice.invoice_number, invoice.title, customers.find((item) => item.id === invoice.customer_party_id)?.legal_name ?? ""].some((value) => value.toLowerCase().includes(q)));
  }, [invoices, search, customers, statusFilter]);
  const selected = invoices.find((invoice) => invoice.invoice_id === selectedId) ?? null;
  const linesQ = useQuery({ queryKey: ["sales-invoice-lines", company?.id, selectedId], enabled: Boolean(client && company && selectedId), queryFn: async () => {
    const { data, error } = await client!.from("sales_invoice_items").select("id,line_number,description,unit,quantity,unit_rate,line_total").eq("company_id", company!.id).eq("invoice_id", selectedId!).order("line_number");
    if (error) throw error; return (data ?? []) as InvoiceLine[];
  }});

  const invoiceBalanceQ = useQuery({ queryKey: ["sales-invoice-detail-balance", company?.id, selectedId], enabled: Boolean(client && company && selectedId), queryFn: async () => {
    const { data, error } = await client!.from("sales_invoice_balances").select("invoice_total,allocated_amount,applied_credit_amount,outstanding_amount").eq("company_id", company!.id).eq("invoice_id", selectedId!).maybeSingle();
    if (error) throw error; return data as { invoice_total: number; allocated_amount: number; applied_credit_amount: number; outstanding_amount: number } | null;
  }});
  const receiptApplicationsQ = useQuery({ queryKey: ["sales-invoice-receipt-applications", company?.id, selectedId], enabled: Boolean(client && company && selectedId), queryFn: async () => {
    const { data, error } = await client!.from("sales_receipt_allocations").select("id,receipt_id,amount,allocated_at").eq("company_id", company!.id).eq("invoice_id", selectedId!).order("allocated_at", { ascending: false });
    if (error) throw error; return data ?? [];
  }});
  const creditApplicationsQ = useQuery({ queryKey: ["sales-invoice-credit-applications", company?.id, selectedId], enabled: Boolean(client && company && selectedId), queryFn: async () => {
    const { data, error } = await client!.from("sales_credit_note_allocations").select("id,credit_note_id,amount,allocated_at").eq("company_id", company!.id).eq("invoice_id", selectedId!).order("allocated_at", { ascending: false });
    if (error) throw error; return data ?? [];
  }});
  const receiptIds = [...new Set((receiptApplicationsQ.data ?? []).map((item) => item.receipt_id))];
  const creditNoteIds = [...new Set((creditApplicationsQ.data ?? []).map((item) => item.credit_note_id))];
  const receiptRefsQ = useQuery({ queryKey: ["sales-invoice-receipt-refs", company?.id, receiptIds], enabled: Boolean(client && company && receiptIds.length), queryFn: async () => {
    const { data, error } = await client!.from("sales_receipts").select("id,receipt_number,receipt_date,currency_code").eq("company_id", company!.id).in("id", receiptIds);
    if (error) throw error; return data ?? [];
  }});
  const creditRefsQ = useQuery({ queryKey: ["sales-invoice-credit-refs", company?.id, creditNoteIds], enabled: Boolean(client && company && creditNoteIds.length), queryFn: async () => {
    const { data, error } = await client!.from("sales_credit_notes").select("id,credit_note_number,credit_note_date,currency_code,reason").eq("company_id", company!.id).in("id", creditNoteIds);
    if (error) throw error; return data ?? [];
  }});

  async function refresh() {
    if (!company) return;
    await Promise.all([qc.invalidateQueries({ queryKey: ["sales-invoices", company.id] }), qc.invalidateQueries({ queryKey: ["sales-invoice-lines", company.id, selectedId] })]);
  }
  async function createDraft(event: FormEvent) {
    event.preventDefault();
    if (!client || !company) return;
    if (!/^\d+(\.\d{1,4})?$/.test(form.quantity) || !/^\d+(\.\d{1,4})?$/.test(form.unit_rate) || Number(form.quantity) <= 0 || Number(form.unit_rate) < 0) {
      setError("Enter a positive quantity and a non-negative rate, using no more than four decimal places."); return;
    }
    if (!form.description.trim()) { setError("Add at least one invoice line description."); return; }
    setBusy(true); setError("");
    try {
      const { data, error: headerError } = await client.from("sales_invoices").insert({
        company_id: company.id, customer_party_id: form.customer_party_id, project_id: form.project_id || null,
        title: form.title.trim(), invoice_date: form.invoice_date, due_date: form.due_date || null,
        currency_code: form.currency_code, discount_amount: form.discount_amount, tax_amount: form.tax_amount,
      }).select("id").single();
      if (headerError) throw headerError;
      const { error: lineError } = await client.from("sales_invoice_items").insert({
        company_id: company.id, invoice_id: data.id, line_number: 1, description: form.description.trim(),
        unit: form.unit.trim() || "item", quantity: form.quantity, unit_rate: form.unit_rate,
      });
      setSelectedId(data.id);
      if (lineError) throw new Error("The draft header was saved, but its first line was not. Open the draft and add the line. " + lineError.message);
      setShowCreate(false); setForm(blank); await refresh();
    } catch (cause) { setError(cause instanceof Error ? cause.message : "Could not create invoice draft."); }
    finally { setBusy(false); }
  }
  async function issueInvoice() {
    if (!client || !company || !selected || selected.status !== "draft" || !canIssue) return;
    setBusy(true); setError(""); setNotice("");
    try {
      const { data, error: rpcError } = await client.rpc("issue_sales_invoice", {
        p_company_id: company.id, p_invoice_id: selected.invoice_id,
      });
      if (rpcError) throw rpcError;
      setNotice(`Invoice issued successfully. Journal reference: ${String(data)}`);
      await refresh();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Could not issue this invoice.");
    } finally { setBusy(false); }
  }

  async function cancelInvoice(event: FormEvent) {
    event.preventDefault();
    if (!client || !company || !selected || !canCancel || !cancelReason.trim()) return;
    setBusy(true); setError(""); setNotice("");
    try {
      const { data, error: rpcError } = await client.rpc("cancel_sales_invoice", {
        p_company_id: company.id,
        p_invoice_id: selected.invoice_id,
        p_cancellation_date: new Date().toISOString().slice(0, 10),
        p_reason: cancelReason.trim(),
      });
      if (rpcError) throw rpcError;
      setShowCancel(false); setCancelReason("");
      setNotice(data ? `Invoice cancelled. Reversal journal: ${String(data)}` : "Draft invoice cancelled. No journal was posted.");
      await refresh();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Could not cancel this invoice.");
    } finally { setBusy(false); }
  }

  async function addLine(event: FormEvent) {
    event.preventDefault();
    if (!client || !company || !selected || selected.status !== "draft") return;
    if (!line.description.trim() || !/^\d+(\.\d{1,4})?$/.test(line.quantity) || !/^\d+(\.\d{1,4})?$/.test(line.unit_rate) || Number(line.quantity) <= 0 || Number(line.unit_rate) < 0) {
      setError("Enter a description, positive quantity and non-negative rate with up to four decimals."); return;
    }
    setBusy(true); setError("");
    try {
      const nextNumber = (linesQ.data ?? []).reduce((max, item) => Math.max(max, item.line_number), 0) + 1;
      const { error } = await client.from("sales_invoice_items").insert({ company_id: company.id, invoice_id: selected.invoice_id, line_number: nextNumber, description: line.description.trim(), unit: line.unit.trim() || "item", quantity: line.quantity, unit_rate: line.unit_rate });
      if (error) throw error;
      setLine({ description: "", unit: "item", quantity: "1", unit_rate: "0" }); setShowAddLine(false); await refresh();
    } catch (cause) { setError(cause instanceof Error ? cause.message : "Could not add invoice line."); }
    finally { setBusy(false); }
  }

  return <div className="sales-workspace-section sales-invoices-page parties-register-layout">
    {showCancel && selected && <Modal title="Cancel invoice" description={selected.status === "issued" ? "The posted journal will be reversed in an open accounting period. The original invoice and journal history will be retained." : "This draft will be marked cancelled. No accounting journal will be created."} eyebrow="SALES / RECEIVABLES" size="medium" onClose={() => setShowCancel(false)} closeDisabled={busy}>
      <form className="sales-data-form" onSubmit={cancelInvoice}>
        <label>Reason for cancellation<textarea required minLength={3} maxLength={500} value={cancelReason} onChange={(e) => setCancelReason(e.target.value)} /></label>
        {error && <div className="form-alert error" role="alert">{error}</div>}
        <div className="modal-actions"><button type="button" className="outline-button" onClick={() => setShowCancel(false)} disabled={busy}>Keep invoice</button><button className="primary-button" disabled={busy || cancelReason.trim().length < 3}>{busy ? "Cancelling…" : "Confirm cancellation"}</button></div>
      </form>
    </Modal>}
    {showCreate && <Modal title="Create customer invoice" description="Save a draft invoice. It will not post to the general ledger or recognise revenue." eyebrow="SALES / RECEIVABLES" size="large" onClose={() => setShowCreate(false)} closeDisabled={busy}>
      <form className="sales-data-form" onSubmit={createDraft}>
        <label>Customer<select required value={form.customer_party_id} onChange={(e) => setForm({ ...form, customer_party_id: e.target.value })}><option value="">Select customer</option>{customers.map((customer) => <option key={customer.id} value={customer.id}>{customer.legal_name}</option>)}</select></label>
        <label>Project (optional)<select value={form.project_id} onChange={(e) => { const project = projects.find((item) => item.id === e.target.value); setForm({ ...form, project_id: e.target.value, currency_code: project?.currency_code || form.currency_code }); }}><option value="">No project selected</option>{projects.filter((project) => !form.customer_party_id || !project.customer_party_id || project.customer_party_id === form.customer_party_id).map((project) => <option key={project.id} value={project.id}>{project.project_code} · {project.name}</option>)}</select></label>
        <label>Invoice title<input required minLength={2} maxLength={200} value={form.title} onChange={(e) => setForm({ ...form, title: e.target.value })} /></label>
        <div className="form-grid"><label>Invoice date<input type="date" required value={form.invoice_date} onChange={(e) => setForm({ ...form, invoice_date: e.target.value })} /></label><label>Due date<input type="date" min={form.invoice_date} value={form.due_date} onChange={(e) => setForm({ ...form, due_date: e.target.value })} /></label></div>
        <div className="form-grid"><label>Currency<input required maxLength={3} value={form.currency_code} onChange={(e) => setForm({ ...form, currency_code: e.target.value.toUpperCase() })} /></label><label>Discount amount<input inputMode="decimal" value={form.discount_amount} onChange={(e) => setForm({ ...form, discount_amount: e.target.value })} /></label><label>Tax amount<input inputMode="decimal" value={form.tax_amount} onChange={(e) => setForm({ ...form, tax_amount: e.target.value })} /></label></div>
        <h3>First invoice line</h3><label>Description<input required value={form.description} onChange={(e) => setForm({ ...form, description: e.target.value })} /></label>
        <div className="form-grid"><label>Unit<input value={form.unit} onChange={(e) => setForm({ ...form, unit: e.target.value })} /></label><label>Quantity<input required inputMode="decimal" value={form.quantity} onChange={(e) => setForm({ ...form, quantity: e.target.value })} /></label><label>Unit rate<input required inputMode="decimal" value={form.unit_rate} onChange={(e) => setForm({ ...form, unit_rate: e.target.value })} /></label></div>
        {error && <div className="form-alert error" role="alert">{error}</div>}
        <div className="modal-actions"><button type="button" className="outline-button" onClick={() => setShowCreate(false)} disabled={busy}>Cancel</button><button className="primary-button" disabled={busy || !canManage}>{busy ? "Saving…" : "Save draft invoice"}</button></div>
      </form>
    </Modal>}
    <div className="workspace-heading"><div><p className="eyebrow">SALES / RECEIVABLES</p><h1>Sales Invoices</h1><p className="page-subtitle">Create, issue and safely cancel customer invoices.</p></div>{canManage && <button className="primary-button" onClick={() => { setError(""); setShowCreate(true); }}><Plus size={16} /> New invoice</button>}</div>
    <div className="stat-strip">
      <div><span>Total invoices</span><strong>{invoices.length}</strong></div>
      <div><span>Drafts</span><strong>{invoices.filter((item) => item.status === "draft").length}</strong></div>
      <div><span>Issued</span><strong>{invoices.filter((item) => item.status === "issued").length}</strong></div>
      <div><span>Cancelled</span><strong>{invoices.filter((item) => item.status === "cancelled").length}</strong></div>
    </div>
    <section className="data-panel sales-invoice-register">
      <div className="list-toolbar">
        <div className="filter-tabs" role="group" aria-label="Filter invoices by status">
          <button type="button" className={statusFilter === "all" ? "selected" : ""} onClick={() => setStatusFilter("all")}>All invoices</button>
          <button type="button" className={statusFilter === "draft" ? "selected" : ""} onClick={() => setStatusFilter("draft")}>Drafts</button>
          <button type="button" className={statusFilter === "issued" ? "selected" : ""} onClick={() => setStatusFilter("issued")}>Issued</button>
          <button type="button" className={statusFilter === "cancelled" ? "selected" : ""} onClick={() => setStatusFilter("cancelled")}>Cancelled</button>
        </div>
        <label className="search-box"><Search size={16} /><input aria-label="Search invoices" placeholder="Search invoice, customer or title" value={search} onChange={(e) => setSearch(e.target.value)} /></label>
      </div>
      {invoicesQ.isLoading ? <p>Loading invoices…</p> : invoicesQ.error ? <div className="form-alert error" role="alert">{(invoicesQ.error as Error).message}</div> : filtered.length === 0 ? <div className="empty-state"><FileText size={28} /><h2>No invoices found</h2><p>Create a draft invoice to start recording customer billings.</p></div> : <div className="table-scroll"><table className="data-table"><thead><tr><th>Invoice</th><th>Customer</th><th>Date</th><th>Due date</th><th>Status</th><th className="numeric">Amount</th></tr></thead><tbody>{filtered.map((invoice) => <tr key={invoice.invoice_id} className={selectedId === invoice.invoice_id ? "selected-row" : ""} onClick={() => setSelectedId(invoice.invoice_id)}><td><button className="text-button" onClick={() => setSelectedId(invoice.invoice_id)}>{invoice.invoice_number}</button><small>{invoice.title}</small></td><td>{customers.find((customer) => customer.id === invoice.customer_party_id)?.legal_name ?? "Customer"}</td><td>{invoice.invoice_date}</td><td>{invoice.due_date ?? "—"}</td><td><span className={"status-pill status-" + invoice.status}>{invoice.status}</span></td><td className="numeric">{money(invoice.total_amount, invoice.currency_code)}</td></tr>)}</tbody></table></div>}
    </section>
    {notice && <div className="form-alert" role="status">{notice}</div>}
    {selected && <section className="detail-panel"><div className="detail-heading"><div><p className="eyebrow">INVOICE DETAILS</p><h2>{selected.invoice_number} · {selected.title}</h2><p>{customers.find((customer) => customer.id === selected.customer_party_id)?.legal_name ?? "Customer"} · {selected.status}</p></div><button className="icon-button" aria-label="Close invoice details" onClick={() => setSelectedId(null)}><X size={16} /></button></div>
      <div className="table-scroll"><table className="data-table"><thead><tr><th>Description</th><th>Qty</th><th>Rate</th><th className="numeric">Line total</th></tr></thead><tbody>{(linesQ.data ?? []).map((item) => <tr key={item.id}><td>{item.description}</td><td>{item.quantity} {item.unit}</td><td>{money(item.unit_rate, selected.currency_code)}</td><td className="numeric">{money(item.line_total, selected.currency_code)}</td></tr>)}</tbody></table></div>
      <section className="invoice-settlement-details" aria-label="Invoice settlement details">
        <h3>Payment and credit position</h3>
        {invoiceBalanceQ.isLoading ? <p>Loading invoice balance…</p> : invoiceBalanceQ.error ? <div className="form-alert error" role="alert">{(invoiceBalanceQ.error as Error).message}</div> : invoiceBalanceQ.data ? <div className="invoice-total">
          <span>Invoice total</span><strong>{money(invoiceBalanceQ.data.invoice_total, selected.currency_code)}</strong>
          <span>Receipts allocated</span><strong>{money(invoiceBalanceQ.data.allocated_amount, selected.currency_code)}</strong>
          <span>Credit notes applied</span><strong>{money(invoiceBalanceQ.data.applied_credit_amount, selected.currency_code)}</strong>
          <span>Outstanding balance</span><strong>{money(invoiceBalanceQ.data.outstanding_amount, selected.currency_code)}</strong>
        </div> : <p>No issued balance is available for this draft invoice.</p>}
        <h4>Receipt allocations</h4>
        {receiptApplicationsQ.isLoading ? <p>Loading receipt history…</p> : receiptApplicationsQ.error ? <div className="form-alert error" role="alert">{(receiptApplicationsQ.error as Error).message}</div> : (receiptApplicationsQ.data ?? []).length ? <div className="table-scroll"><table className="data-table"><thead><tr><th>Receipt</th><th>Allocated on</th><th className="numeric">Amount</th></tr></thead><tbody>{(receiptApplicationsQ.data ?? []).map((allocation) => { const receipt = (receiptRefsQ.data ?? []).find((item) => item.id === allocation.receipt_id); return <tr key={allocation.id}><td>{receipt?.receipt_number ?? "Receipt"}</td><td>{new Date(allocation.allocated_at).toLocaleDateString("en-GB")}</td><td className="numeric">{money(Number(allocation.amount), selected.currency_code)}</td></tr>; })}</tbody></table></div> : <p className="empty-state">No receipts have been allocated to this invoice.</p>}
        <h4>Credit-note applications</h4>
        {creditApplicationsQ.isLoading ? <p>Loading credit history…</p> : creditApplicationsQ.error ? <div className="form-alert error" role="alert">{(creditApplicationsQ.error as Error).message}</div> : (creditApplicationsQ.data ?? []).length ? <div className="table-scroll"><table className="data-table"><thead><tr><th>Credit note</th><th>Reason</th><th>Applied on</th><th className="numeric">Amount</th></tr></thead><tbody>{(creditApplicationsQ.data ?? []).map((allocation) => { const credit = (creditRefsQ.data ?? []).find((item) => item.id === allocation.credit_note_id); return <tr key={allocation.id}><td>{credit?.credit_note_number ?? "Credit note"}</td><td>{credit?.reason ?? "—"}</td><td>{new Date(allocation.allocated_at).toLocaleDateString("en-GB")}</td><td className="numeric">{money(Number(allocation.amount), selected.currency_code)}</td></tr>; })}</tbody></table></div> : <p className="empty-state">No credit notes have been applied to this invoice.</p>}
      </section>
      <div className="invoice-total"><span>Subtotal</span><strong>{money(selected.subtotal, selected.currency_code)}</strong><span>Discount</span><strong>{money(selected.discount_amount, selected.currency_code)}</strong><span>Tax</span><strong>{money(selected.tax_amount, selected.currency_code)}</strong><span>Total</span><strong>{money(selected.total_amount, selected.currency_code)}</strong></div>
      {selected.status === "draft" && canIssue && <div className="modal-actions"><button type="button" className="primary-button" disabled={busy} onClick={issueInvoice}>{busy ? "Processing…" : "Issue invoice"}</button></div>}
      {(selected.status === "draft" || selected.status === "issued") && canCancel && <div className="modal-actions"><button type="button" className="outline-button" disabled={busy} onClick={() => { setError(""); setShowCancel(true); }}>Cancel invoice</button></div>}
      {selected.status === "draft" && canManage && <div className="modal-actions"><button type="button" className="outline-button" disabled={busy} onClick={() => { setError(""); setShowAddLine(true); }}>Add invoice line</button></div>}
      {showAddLine && selected && <Modal title="Add invoice line" description={`Add another item to draft ${selected.invoice_number}.`} eyebrow="SALES / RECEIVABLES" size="medium" onClose={() => setShowAddLine(false)} closeDisabled={busy}><form className="sales-data-form" onSubmit={addLine}><label>Description<input required value={line.description} onChange={(e) => setLine({ ...line, description: e.target.value })} /></label><div className="form-grid"><label>Unit<input value={line.unit} onChange={(e) => setLine({ ...line, unit: e.target.value })} /></label><label>Quantity<input required inputMode="decimal" value={line.quantity} onChange={(e) => setLine({ ...line, quantity: e.target.value })} /></label><label>Rate<input required inputMode="decimal" value={line.unit_rate} onChange={(e) => setLine({ ...line, unit_rate: e.target.value })} /></label></div>{error && <div className="form-alert error" role="alert">{error}</div>}<div className="modal-actions"><button type="button" className="outline-button" onClick={() => setShowAddLine(false)} disabled={busy}>Close</button><button className="primary-button" disabled={busy}>{busy ? "Adding…" : "Add line"}</button></div></form></Modal>}
      {error && <div className="form-alert error" role="alert">{error}</div>}
    </section>}
    <ReceivablesReconciliationPanel />
  </div>;
}
