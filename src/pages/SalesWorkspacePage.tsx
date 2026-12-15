import { useState, type FormEvent } from "react";
import { CreditCard, FileText, Receipt, Wallet } from "lucide-react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useAuth } from "../contexts/AuthContext";
import SalesInvoicesPage from "./SalesInvoicesPage";
import Modal from "../components/Modal";
import CustomerStatementPanel from "./CustomerStatementPanel";
import SalesReportsPanel from "./SalesReportsPanel";

type Customer = { id: string; legal_name: string; trading_name: string | null };
type InvoiceBalance = { invoice_id: string; invoice_number: string; customer_party_id: string; invoice_date: string; due_date: string | null; currency_code: string; status: string; invoice_total: number; allocated_amount: number; outstanding_amount: number; applied_credit_amount: number };
type ReceiptBalance = { receipt_id: string; receipt_number: string; customer_party_id: string; receipt_date: string; currency_code: string; amount: number; status: string; allocated_amount: number; unallocated_amount: number };
type CreditBalance = { credit_note_id: string; credit_note_number: string; invoice_id: string; customer_party_id: string; credit_note_date: string; currency_code: string; reason: string; status: string; total_amount: number; applied_amount: number; unapplied_amount: number };
type Account = { id: string; account_code: string; account_name: string; account_subtype: string };
type Receivable = { customer_party_id: string; currency_code: string; invoice_outstanding: number; unapplied_receipts: number; unapplied_credit_notes: number; net_receivable: number };

const today = () => new Date().toISOString().slice(0, 10);
const amount = (value: number, currency: string) => new Intl.NumberFormat("en-GH", { style: "currency", currency, minimumFractionDigits: 2 }).format(Number(value || 0));
const validAmount = (value: string) => /^\d+(\.\d{1,4})?$/.test(value) && Number(value) > 0;
const newKey = (prefix: string) => prefix + ":" + crypto.randomUUID();

function useSalesCustomers(companyId?: string) {
  const { client } = useAuth();
  return useQuery({
    queryKey: ["sales-workspace-customers", companyId],
    enabled: Boolean(client && companyId),
    queryFn: async () => {
      const { data, error } = await client!.from("business_parties").select("id,legal_name,trading_name").eq("company_id", companyId!).eq("is_customer", true).order("legal_name");
      if (error) throw error;
      return (data ?? []) as Customer[];
    },
  });
}

function ReceiptsPanel() {
  const { client, company, permissions, roleCode } = useAuth();
  const qc = useQueryClient();
  const canManage = permissions.includes("sales_receipts.manage") || ["owner", "admin", "accountant"].includes(roleCode ?? "");
  const canPost = permissions.includes("sales_receipts.post") || ["owner", "admin", "accountant"].includes(roleCode ?? "");
  const canAllocate = permissions.includes("sales_receipts.allocate") || ["owner", "admin", "accountant"].includes(roleCode ?? "");
  const customersQ = useSalesCustomers(company?.id);
  const [showForm, setShowForm] = useState(false);
  const [customerId, setCustomerId] = useState("");
  const [receiptDate, setReceiptDate] = useState(today());
  const [receiptAmount, setReceiptAmount] = useState("");
  const [method, setMethod] = useState<"cash" | "bank" | "mobile_money">("bank");
  const [accountId, setAccountId] = useState("");
  const [reference, setReference] = useState("");
  const [notes, setNotes] = useState("");
  const [allocating, setAllocating] = useState<ReceiptBalance | null>(null);
  const [receiptDetails, setReceiptDetails] = useState<ReceiptBalance | null>(null);
  const [invoiceId, setInvoiceId] = useState("");
  const [allocationAmount, setAllocationAmount] = useState("");
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [busy, setBusy] = useState(false);

  const accountsQ = useQuery({
    queryKey: ["sales-receipt-accounts", company?.id, method],
    enabled: Boolean(client && company && canManage),
    queryFn: async () => {
      const subtype = method === "mobile_money" ? "mobile_money" : method;
      const { data, error } = await client!.from("chart_of_accounts").select("id,account_code,account_name,account_subtype").eq("company_id", company!.id).eq("account_type", "asset").eq("account_subtype", subtype).eq("is_active", true).eq("is_postable", true).order("account_code");
      if (error) throw error;
      return (data ?? []) as Account[];
    },
  });
  const receiptsQ = useQuery({
    queryKey: ["sales-receipt-balances", company?.id],
    enabled: Boolean(client && company),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_receipt_balances").select("*").eq("company_id", company!.id).order("receipt_date", { ascending: false });
      if (error) throw error;
      return (data ?? []) as ReceiptBalance[];
    },
  });
  const receiptAllocationsQ = useQuery({
    queryKey: ["sales-receipt-allocation-history", company?.id, receiptDetails?.receipt_id],
    enabled: Boolean(client && company && receiptDetails),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_receipt_allocations").select("id,invoice_id,amount,allocated_at").eq("company_id", company!.id).eq("receipt_id", receiptDetails!.receipt_id).order("allocated_at", { ascending: false });
      if (error) throw error; return data ?? [];
    },
  });
  const allocationInvoiceIds = [...new Set((receiptAllocationsQ.data ?? []).map((item) => item.invoice_id))];
  const allocationInvoicesQ = useQuery({
    queryKey: ["sales-receipt-allocation-invoices", company?.id, allocationInvoiceIds],
    enabled: Boolean(client && company && allocationInvoiceIds.length),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_invoices").select("id,invoice_number,title").eq("company_id", company!.id).in("id", allocationInvoiceIds);
      if (error) throw error; return data ?? [];
    },
  });
  const invoicesQ = useQuery({
    queryKey: ["sales-invoice-balances-for-receipts", company?.id, allocating?.customer_party_id],
    enabled: Boolean(client && company && allocating),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_invoice_balances").select("*").eq("company_id", company!.id).eq("customer_party_id", allocating!.customer_party_id).eq("status", "issued").gt("outstanding_amount", 0).order("invoice_date");
      if (error) throw error;
      return (data ?? []) as InvoiceBalance[];
    },
  });
  const receivablesQ = useQuery({
    queryKey: ["sales-customer-receivable-balances", company?.id],
    enabled: Boolean(client && company),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_customer_receivable_balances").select("*").eq("company_id", company!.id).order("currency_code");
      if (error) throw error;
      return (data ?? []) as Receivable[];
    },
  });
  const customers = customersQ.data ?? [];
  const receipts = receiptsQ.data ?? [];
  const customerName = (id: string) => customers.find((c) => c.id === id)?.legal_name ?? "Customer";

  async function refresh() {
    if (!company) return;
    await Promise.all([
      qc.invalidateQueries({ queryKey: ["sales-receipt-balances", company.id] }),
      qc.invalidateQueries({ queryKey: ["sales-invoice-balances-for-receipts", company.id] }),
      qc.invalidateQueries({ queryKey: ["sales-customer-receivable-balances", company.id] }),
    ]);
  }
  async function createReceipt(e: FormEvent) {
    e.preventDefault();
    if (!client || !company) return;
    if (!validAmount(receiptAmount)) { setError("Enter a positive receipt amount with no more than four decimal places."); return; }
    if (!accountId) { setError("Select the cash, bank or mobile-money account that received the payment."); return; }
    setBusy(true); setError(""); setNotice("");
    try {
      const { error } = await client.from("sales_receipts").insert({
        company_id: company.id, customer_party_id: customerId, receipt_date: receiptDate,
        currency_code: company.base_currency ?? "GHS", amount: receiptAmount,
        payment_method: method, payment_account_id: accountId,
        external_reference: reference.trim() || null, notes: notes.trim() || null,
      });
      if (error) throw error;
      setShowForm(false); setReceiptAmount(""); setReference(""); setNotes(""); setAccountId("");
      setNotice("Receipt draft saved. Post it to record the cash, bank or mobile-money movement in the general ledger.");
      await refresh();
    } catch (cause) { setError(cause instanceof Error ? cause.message : "Could not save receipt."); }
    finally { setBusy(false); }
  }
  async function postReceipt(receipt: ReceiptBalance) {
    if (!client || !company || receipt.status !== "draft" || !canPost) return;
    setBusy(true); setError(""); setNotice("");
    try {
      const { data, error } = await client.rpc("post_sales_receipt", { p_company_id: company.id, p_receipt_id: receipt.receipt_id });
      if (error) throw error;
      setNotice("Receipt posted successfully. Journal reference: " + String(data));
      await refresh();
    } catch (cause) { setError(cause instanceof Error ? cause.message : "Could not post receipt."); }
    finally { setBusy(false); }
  }
  async function allocateReceipt(e: FormEvent) {
    e.preventDefault();
    if (!client || !company || !allocating || !invoiceId) return;
    if (!validAmount(allocationAmount)) { setError("Enter a positive allocation amount with no more than four decimal places."); return; }
    setBusy(true); setError(""); setNotice("");
    try {
      const { error } = await client.rpc("allocate_sales_receipt", {
        p_company_id: company.id, p_receipt_id: allocating.receipt_id,
        p_invoice_id: invoiceId, p_amount: allocationAmount, p_idempotency_key: newKey("receipt-allocation"),
      });
      if (error) throw error;
      setAllocating(null); setInvoiceId(""); setAllocationAmount("");
      setNotice("Receipt allocation saved. The invoice balance has been updated; no second journal entry was created.");
      await refresh();
    } catch (cause) { setError(cause instanceof Error ? cause.message : "Could not allocate receipt."); }
    finally { setBusy(false); }
  }

  return <section className="sales-workspace-section">
    <div className="workspace-heading"><div><p className="eyebrow">CASH RECEIPTS</p><h2>Customer receipts</h2><p className="page-subtitle">Capture payments, post them to the selected account and allocate them to issued invoices.</p></div>{canManage && <button className="primary-button" onClick={() => { setError(""); setShowForm(true); }}><Receipt size={16} /> Record receipt</button>}</div>
    {showForm && <Modal title="Record customer receipt" description="Save a receipt draft, then post it before allocating it to issued invoices." eyebrow="CASH RECEIPTS" size="large" onClose={() => setShowForm(false)} closeDisabled={busy}><form className="sales-data-form" onSubmit={createReceipt}>
      <h3>New customer receipt</h3>
      <div className="form-grid"><label>Customer<select required value={customerId} onChange={(e) => setCustomerId(e.target.value)}><option value="">Select customer</option>{customers.map(c => <option key={c.id} value={c.id}>{c.legal_name}</option>)}</select></label><label>Receipt date<input type="date" required value={receiptDate} onChange={e => setReceiptDate(e.target.value)} /></label></div>
      <div className="form-grid"><label>Amount<input required inputMode="decimal" value={receiptAmount} onChange={e => setReceiptAmount(e.target.value)} placeholder="0.00" /></label><label>Payment method<select value={method} onChange={e => { setMethod(e.target.value as typeof method); setAccountId(""); }}><option value="cash">Cash</option><option value="bank">Bank</option><option value="mobile_money">Mobile money</option></select></label></div>
      <label>Receiving account<select required value={accountId} onChange={e => setAccountId(e.target.value)}><option value="">Select account</option>{(accountsQ.data ?? []).map(a => <option key={a.id} value={a.id}>{a.account_code} · {a.account_name}</option>)}</select></label>
      <div className="form-grid"><label>External reference (optional)<input maxLength={120} value={reference} onChange={e => setReference(e.target.value)} /></label><label>Notes (optional)<input maxLength={1000} value={notes} onChange={e => setNotes(e.target.value)} /></label></div>
      {accountsQ.error && <div className="form-alert error" role="alert">{(accountsQ.error as Error).message}</div>}
      {error && <div className="form-alert error" role="alert">{error}</div>}
      <div className="modal-actions"><button type="button" className="outline-button" onClick={() => setShowForm(false)} disabled={busy}>Close</button><button className="primary-button" disabled={busy || !canManage}>{busy ? "Saving…" : "Save receipt draft"}</button></div>
    </form></Modal>}
    {allocating && <Modal title={`Allocate ${allocating.receipt_number}`} description="Apply the posted receipt to an issued customer invoice." eyebrow="CASH RECEIPTS" size="medium" onClose={() => setAllocating(null)} closeDisabled={busy}><form className="sales-data-form" onSubmit={allocateReceipt}>
      <h3>Allocate {allocating.receipt_number}</h3><p>Unallocated amount: <strong>{amount(allocating.unallocated_amount, allocating.currency_code)}</strong></p>
      <label>Issued invoice<select required value={invoiceId} onChange={e => { setInvoiceId(e.target.value); const selected = (invoicesQ.data ?? []).find(i => i.invoice_id === e.target.value); setAllocationAmount(selected ? String(Math.min(selected.outstanding_amount, allocating.unallocated_amount)) : ""); }}><option value="">Select invoice</option>{(invoicesQ.data ?? []).map(i => <option key={i.invoice_id} value={i.invoice_id}>{i.invoice_number} · Outstanding {amount(i.outstanding_amount, i.currency_code)}</option>)}</select></label>
      <label>Allocation amount<input required inputMode="decimal" value={allocationAmount} onChange={e => setAllocationAmount(e.target.value)} /></label>
      {error && <div className="form-alert error" role="alert">{error}</div>}
      <div className="modal-actions"><button type="button" className="outline-button" onClick={() => setAllocating(null)} disabled={busy}>Close</button><button className="primary-button" disabled={busy || !canAllocate || allocating.status !== "posted"}>{busy ? "Allocating…" : "Allocate receipt"}</button></div>
    </form></Modal>}
    {receivablesQ.isLoading ? <p>Loading customer balances…</p> : receivablesQ.error ? <div className="form-alert error" role="alert">{(receivablesQ.error as Error).message}</div> : <div className="table-scroll"><table className="data-table"><thead><tr><th>Customer</th><th>Currency</th><th>Invoice balance</th><th>Unapplied receipts</th><th>Unapplied credits</th><th className="numeric">Net receivable</th></tr></thead><tbody>{(receivablesQ.data ?? []).map((r, i) => <tr key={r.customer_party_id + r.currency_code + i}><td>{customerName(r.customer_party_id)}</td><td>{r.currency_code}</td><td>{amount(r.invoice_outstanding, r.currency_code)}</td><td>{amount(r.unapplied_receipts, r.currency_code)}</td><td>{amount(r.unapplied_credit_notes, r.currency_code)}</td><td className="numeric"><strong>{amount(r.net_receivable, r.currency_code)}</strong></td></tr>)}</tbody></table>{(receivablesQ.data ?? []).length === 0 && <p className="empty-state">No customer receivables recorded yet.</p>}</div>}
    <h3>Receipt register</h3>
    {receiptsQ.isLoading ? <p>Loading receipts…</p> : receiptsQ.error ? <div className="form-alert error" role="alert">{(receiptsQ.error as Error).message}</div> : <div className="table-scroll"><table className="data-table"><thead><tr><th>Receipt</th><th>Customer</th><th>Date</th><th>Status</th><th>Allocated</th><th>Unallocated</th><th className="numeric">Amount</th><th>Actions</th></tr></thead><tbody>{receipts.map(r => <tr key={r.receipt_id}><td>{r.receipt_number}</td><td>{customerName(r.customer_party_id)}</td><td>{r.receipt_date}</td><td><span className={"status-pill status-" + r.status}>{r.status}</span></td><td>{amount(r.allocated_amount, r.currency_code)}</td><td>{amount(r.unallocated_amount, r.currency_code)}</td><td className="numeric">{amount(r.amount, r.currency_code)}</td><td><button className="text-button" onClick={() => setReceiptDetails(r)}>Details</button>{r.status === "draft" && canPost ? <button className="text-button" disabled={busy} onClick={() => void postReceipt(r)}>Post</button> : null}{r.status === "posted" && r.unallocated_amount > 0 && canAllocate ? <button className="text-button" disabled={busy} onClick={() => { setError(""); setAllocating(r); }}>Allocate</button> : null}</td></tr>)}</tbody></table>{receipts.length === 0 && <p className="empty-state">No customer receipts recorded yet.</p>}</div>}
    {receiptDetails && <Modal title={receiptDetails.receipt_number} description="Receipt posting and invoice allocation history. Allocation is a subledger application and does not create a second journal entry." eyebrow="RECEIPT HISTORY" size="large" onClose={() => setReceiptDetails(null)}>
      <div className="detail-panel">
        <div className="invoice-total"><span>Receipt amount</span><strong>{amount(receiptDetails.amount, receiptDetails.currency_code)}</strong><span>Allocated</span><strong>{amount(receiptDetails.allocated_amount, receiptDetails.currency_code)}</strong><span>Unallocated</span><strong>{amount(receiptDetails.unallocated_amount, receiptDetails.currency_code)}</strong><span>Status</span><strong>{receiptDetails.status}</strong></div>
        <h3>Invoice allocations</h3>
        {receiptAllocationsQ.isLoading ? <p>Loading allocation history…</p> : receiptAllocationsQ.error ? <div className="form-alert error" role="alert">{(receiptAllocationsQ.error as Error).message}</div> : (receiptAllocationsQ.data ?? []).length ? <div className="table-scroll"><table className="data-table"><thead><tr><th>Invoice</th><th>Allocated on</th><th className="numeric">Amount</th></tr></thead><tbody>{(receiptAllocationsQ.data ?? []).map((allocation) => { const invoice = (allocationInvoicesQ.data ?? []).find((item) => item.id === allocation.invoice_id); return <tr key={allocation.id}><td>{invoice?.invoice_number ?? "Invoice"}{invoice?.title ? <small>{invoice.title}</small> : null}</td><td>{new Date(allocation.allocated_at).toLocaleDateString("en-GB")}</td><td className="numeric">{amount(Number(allocation.amount), receiptDetails.currency_code)}</td></tr>; })}</tbody></table></div> : <p className="empty-state">No invoice allocations recorded for this receipt.</p>}
      </div>
    </Modal>}
    {notice && <div className="form-alert" role="status">{notice}</div>}{error && !showForm && !allocating && <div className="form-alert error" role="alert">{error}</div>}
  </section>;
}

function CreditNotesPanel() {
  const { client, company, permissions, roleCode } = useAuth();
  const qc = useQueryClient();
  const canManage = permissions.includes("sales_credit_notes.manage") || ["owner", "admin", "accountant"].includes(roleCode ?? "");
  const canIssue = permissions.includes("sales_credit_notes.issue") || ["owner", "admin", "accountant"].includes(roleCode ?? "");
  const canApply = permissions.includes("sales_credit_notes.apply") || ["owner", "admin", "accountant"].includes(roleCode ?? "");
  const customersQ = useSalesCustomers(company?.id);
  const [showForm, setShowForm] = useState(false);
  const [invoiceId, setInvoiceId] = useState("");
  const [reason, setReason] = useState("");
  const [description, setDescription] = useState("");
  const [unit, setUnit] = useState("item");
  const [quantity, setQuantity] = useState("1");
  const [rate, setRate] = useState("0");
  const [date, setDate] = useState(today());
  const [selected, setSelected] = useState<CreditBalance | null>(null);
  const [creditDetails, setCreditDetails] = useState<CreditBalance | null>(null);
  const [applyAmount, setApplyAmount] = useState("");
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [busy, setBusy] = useState(false);
  const invoicesQ = useQuery({
    queryKey: ["sales-invoice-balances-for-credit-notes", company?.id],
    enabled: Boolean(client && company && canManage),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_invoice_balances").select("*").eq("company_id", company!.id).eq("status", "issued").gt("outstanding_amount", 0).order("invoice_date", { ascending: false });
      if (error) throw error;
      return (data ?? []) as InvoiceBalance[];
    },
  });
  const creditsQ = useQuery({
    queryKey: ["sales-credit-note-balances", company?.id],
    enabled: Boolean(client && company),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_credit_note_balances").select("*").eq("company_id", company!.id).order("credit_note_date", { ascending: false });
      if (error) throw error;
      return (data ?? []) as CreditBalance[];
    },
  });
  const creditApplicationsQ = useQuery({
    queryKey: ["sales-credit-note-application-history", company?.id, creditDetails?.credit_note_id],
    enabled: Boolean(client && company && creditDetails),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_credit_note_allocations").select("id,invoice_id,amount,allocated_at").eq("company_id", company!.id).eq("credit_note_id", creditDetails!.credit_note_id).order("allocated_at", { ascending: false });
      if (error) throw error; return data ?? [];
    },
  });
  const appliedInvoiceIds = [...new Set((creditApplicationsQ.data ?? []).map((item) => item.invoice_id))];
  const appliedInvoicesQ = useQuery({
    queryKey: ["sales-credit-note-application-invoices", company?.id, appliedInvoiceIds],
    enabled: Boolean(client && company && appliedInvoiceIds.length),
    queryFn: async () => {
      const { data, error } = await client!.from("sales_invoices").select("id,invoice_number,title").eq("company_id", company!.id).in("id", appliedInvoiceIds);
      if (error) throw error; return data ?? [];
    },
  });
  const customers = customersQ.data ?? [];
  const invoices = invoicesQ.data ?? [];
  const customerName = (id: string) => customers.find(c => c.id === id)?.legal_name ?? "Customer";
  async function refresh() {
    if (!company) return;
    await Promise.all([
      qc.invalidateQueries({ queryKey: ["sales-credit-note-balances", company.id] }),
      qc.invalidateQueries({ queryKey: ["sales-invoice-balances-for-credit-notes", company.id] }),
      qc.invalidateQueries({ queryKey: ["sales-customer-receivable-balances", company.id] }),
    ]);
  }
  async function createCredit(e: FormEvent) {
    e.preventDefault();
    if (!client || !company) return;
    if (!invoiceId || reason.trim().length < 3 || !description.trim() || !validAmount(quantity) || !/^\d+(\.\d{1,4})?$/.test(rate) || Number(rate) < 0) {
      setError("Select an invoice, enter a reason and description, and provide a valid quantity and rate (up to four decimals)."); return;
    }
    const invoice = invoices.find(i => i.invoice_id === invoiceId);
    if (!invoice) { setError("Select a valid issued invoice."); return; }
    setBusy(true); setError(""); setNotice("");
    try {
      const { data, error: headerError } = await client.from("sales_credit_notes").insert({
        company_id: company.id, invoice_id: invoice.invoice_id, customer_party_id: invoice.customer_party_id,
        credit_note_date: date, currency_code: invoice.currency_code, reason: reason.trim(),
        discount_amount: 0, tax_amount: 0,
      }).select("id").single();
      if (headerError) throw headerError;
      const { error: lineError } = await client.from("sales_credit_note_items").insert({
        company_id: company.id, credit_note_id: data.id, line_number: 1,
        description: description.trim(), unit: unit.trim() || "item", quantity, unit_rate: rate,
      });
      if (lineError) throw new Error("The credit-note draft was saved, but its first line was not. " + lineError.message);
      setShowForm(false); setReason(""); setDescription(""); setRate("0"); setQuantity("1"); setInvoiceId("");
      setNotice("Credit-note draft saved. Review it and issue it to post the receivable adjustment.");
      await refresh();
    } catch (cause) { setError(cause instanceof Error ? cause.message : "Could not create credit note."); }
    finally { setBusy(false); }
  }
  async function issueCredit(credit: CreditBalance) {
    if (!client || !company || !canIssue || credit.status !== "draft") return;
    setBusy(true); setError(""); setNotice("");
    try {
      const { data, error } = await client.rpc("issue_sales_credit_note", { p_company_id: company.id, p_credit_note_id: credit.credit_note_id });
      if (error) throw error;
      setNotice("Credit note issued. Journal reference: " + String(data));
      await refresh();
    } catch (cause) { setError(cause instanceof Error ? cause.message : "Could not issue credit note."); }
    finally { setBusy(false); }
  }
  async function applyCredit(e: FormEvent) {
    e.preventDefault();
    if (!client || !company || !selected) return;
    if (!validAmount(applyAmount)) { setError("Enter a positive application amount with no more than four decimal places."); return; }
    setBusy(true); setError(""); setNotice("");
    try {
      const { error } = await client.rpc("allocate_sales_credit_note", {
        p_company_id: company.id, p_credit_note_id: selected.credit_note_id,
        p_amount: applyAmount, p_idempotency_key: newKey("credit-note-application"),
      });
      if (error) throw error;
      setSelected(null); setApplyAmount("");
      setNotice("Credit note applied to its original invoice. The application updates the subledger without creating another journal entry.");
      await refresh();
    } catch (cause) { setError(cause instanceof Error ? cause.message : "Could not apply credit note."); }
    finally { setBusy(false); }
  }
  return <section className="sales-workspace-section">
    <div className="workspace-heading"><div><p className="eyebrow">CREDIT NOTES</p><h2>Customer credit notes</h2><p className="page-subtitle">Create a credit against an issued invoice, issue the adjustment and apply it to the original invoice.</p></div>{canManage && <button className="primary-button" onClick={() => { setError(""); setShowForm(true); }}><CreditCard size={16} /> New credit note</button>}</div>
    {showForm && <Modal title="Create credit note" description="Prepare a credit note against an issued invoice. Review it before issuing." eyebrow="CREDIT NOTES" size="large" onClose={() => setShowForm(false)} closeDisabled={busy}><form className="sales-data-form" onSubmit={createCredit}>
      <h3>New credit note draft</h3>
      <label>Original invoice<select required value={invoiceId} onChange={e => setInvoiceId(e.target.value)}><option value="">Select issued invoice</option>{invoices.map(i => <option key={i.invoice_id} value={i.invoice_id}>{i.invoice_number} · {customerName(i.customer_party_id)} · Outstanding {amount(i.outstanding_amount, i.currency_code)}</option>)}</select></label>
      <label>Reason<input required minLength={3} maxLength={500} value={reason} onChange={e => setReason(e.target.value)} placeholder="Reason for credit note" /></label>
      <label>Credit note date<input type="date" required value={date} onChange={e => setDate(e.target.value)} /></label>
      <h3>Credit note line</h3><label>Description<input required maxLength={500} value={description} onChange={e => setDescription(e.target.value)} /></label>
      <div className="form-grid"><label>Unit<input value={unit} onChange={e => setUnit(e.target.value)} /></label><label>Quantity<input required inputMode="decimal" value={quantity} onChange={e => setQuantity(e.target.value)} /></label><label>Unit rate<input required inputMode="decimal" value={rate} onChange={e => setRate(e.target.value)} /></label></div>
      <p className="form-hint">Tax-bearing credit notes are not enabled until the company tax configuration is supported. The database validates the credit against the original invoice.</p>
      {error && <div className="form-alert error" role="alert">{error}</div>}
      <div className="modal-actions"><button type="button" className="outline-button" onClick={() => setShowForm(false)} disabled={busy}>Close</button><button className="primary-button" disabled={busy || !canManage}>{busy ? "Saving…" : "Save credit note draft"}</button></div>
    </form></Modal>}
    {selected && <Modal title={`Apply ${selected.credit_note_number}`} description="Apply the available credit to its original invoice." eyebrow="CREDIT NOTES" size="medium" onClose={() => setSelected(null)} closeDisabled={busy}><form className="sales-data-form" onSubmit={applyCredit}>
      <h3>Apply {selected.credit_note_number}</h3><p>Original invoice: {invoices.find(i => i.invoice_id === selected.invoice_id)?.invoice_number ?? "Original invoice"} · Unapplied credit: <strong>{amount(selected.unapplied_amount, selected.currency_code)}</strong></p>
      <label>Amount to apply<input required inputMode="decimal" value={applyAmount} onChange={e => setApplyAmount(e.target.value)} /></label>
      {error && <div className="form-alert error" role="alert">{error}</div>}
      <div className="modal-actions"><button type="button" className="outline-button" onClick={() => setSelected(null)} disabled={busy}>Close</button><button className="primary-button" disabled={busy || !canApply || selected.status !== "issued" || selected.unapplied_amount <= 0}>{busy ? "Applying…" : "Apply to original invoice"}</button></div>
    </form></Modal>}
    {creditsQ.isLoading ? <p>Loading credit notes…</p> : creditsQ.error ? <div className="form-alert error" role="alert">{(creditsQ.error as Error).message}</div> : <div className="table-scroll"><table className="data-table"><thead><tr><th>Credit note</th><th>Customer</th><th>Date</th><th>Reason</th><th>Status</th><th>Applied</th><th>Unapplied</th><th className="numeric">Total</th><th>Actions</th></tr></thead><tbody>{(creditsQ.data ?? []).map(c => <tr key={c.credit_note_id}><td>{c.credit_note_number}</td><td>{customerName(c.customer_party_id)}</td><td>{c.credit_note_date}</td><td>{c.reason}</td><td><span className={"status-pill status-" + c.status}>{c.status}</span></td><td>{amount(c.applied_amount, c.currency_code)}</td><td>{amount(c.unapplied_amount, c.currency_code)}</td><td className="numeric">{amount(c.total_amount, c.currency_code)}</td><td><button className="text-button" onClick={() => setCreditDetails(c)}>Details</button>{c.status === "draft" && canIssue ? <button className="text-button" disabled={busy} onClick={() => void issueCredit(c)}>Issue</button> : null}{c.status === "issued" && c.unapplied_amount > 0 && canApply ? <button className="text-button" disabled={busy} onClick={() => { const originalInvoice = invoices.find(i => i.invoice_id === c.invoice_id); setError(""); setSelected(c); setApplyAmount(String(Math.min(c.unapplied_amount, originalInvoice?.outstanding_amount ?? c.unapplied_amount))); }}>Apply</button> : null}</td></tr>)}</tbody></table>{(creditsQ.data ?? []).length === 0 && <p className="empty-state">No customer credit notes recorded yet.</p>}</div>}
    {creditDetails && <Modal title={creditDetails.credit_note_number} description="Original invoice and credit-note application history." eyebrow="CREDIT NOTE HISTORY" size="large" onClose={() => setCreditDetails(null)}>
      <div className="detail-panel">
        <p><strong>Reason:</strong> {creditDetails.reason}</p>
        <div className="invoice-total"><span>Credit note total</span><strong>{amount(creditDetails.total_amount, creditDetails.currency_code)}</strong><span>Applied</span><strong>{amount(creditDetails.applied_amount, creditDetails.currency_code)}</strong><span>Unapplied</span><strong>{amount(creditDetails.unapplied_amount, creditDetails.currency_code)}</strong><span>Status</span><strong>{creditDetails.status}</strong></div>
        <h3>Applications to original invoice</h3>
        {creditApplicationsQ.isLoading ? <p>Loading application history…</p> : creditApplicationsQ.error ? <div className="form-alert error" role="alert">{(creditApplicationsQ.error as Error).message}</div> : (creditApplicationsQ.data ?? []).length ? <div className="table-scroll"><table className="data-table"><thead><tr><th>Invoice</th><th>Applied on</th><th className="numeric">Amount</th></tr></thead><tbody>{(creditApplicationsQ.data ?? []).map((application) => { const invoice = (appliedInvoicesQ.data ?? []).find((item) => item.id === application.invoice_id); return <tr key={application.id}><td>{invoice?.invoice_number ?? "Original invoice"}{invoice?.title ? <small>{invoice.title}</small> : null}</td><td>{new Date(application.allocated_at).toLocaleDateString("en-GB")}</td><td className="numeric">{amount(Number(application.amount), creditDetails.currency_code)}</td></tr>; })}</tbody></table></div> : <p className="empty-state">No applications recorded for this credit note.</p>}
      </div>
    </Modal>}
    {notice && <div className="form-alert" role="status">{notice}</div>}{error && !showForm && !selected && <div className="form-alert error" role="alert">{error}</div>}
  </section>;
}

export default function SalesWorkspacePage() {
  const [tab, setTab] = useState<"invoices" | "receipts" | "credits" | "statements" | "reports">("invoices");
  return <div className="page-content sales-workspace-page parties-register-layout">
    <div className="toolbar sales-workspace-tabs" role="tablist" aria-label="Sales and invoicing sections">
      <button type="button" role="tab" aria-selected={tab === "invoices"} className={tab === "invoices" ? "primary-button" : "outline-button"} onClick={() => setTab("invoices")}><FileText size={15} /> Invoices</button>
      <button type="button" role="tab" aria-selected={tab === "receipts"} className={tab === "receipts" ? "primary-button" : "outline-button"} onClick={() => setTab("receipts")}><Wallet size={15} /> Receipts &amp; balances</button>
      <button type="button" role="tab" aria-selected={tab === "credits"} className={tab === "credits" ? "primary-button" : "outline-button"} onClick={() => setTab("credits")}><CreditCard size={15} /> Credit notes</button>
      <button type="button" role="tab" aria-selected={tab === "statements"} className={tab === "statements" ? "primary-button" : "outline-button"} onClick={() => setTab("statements")}><FileText size={15} /> Customer statements</button>
      <button type="button" role="tab" aria-selected={tab === "reports"} className={tab === "reports" ? "primary-button" : "outline-button"} onClick={() => setTab("reports")}><FileText size={15} /> Sales reports</button>
    </div>
    {tab === "invoices" ? <SalesInvoicesPage /> : tab === "receipts" ? <ReceiptsPanel /> : tab === "credits" ? <CreditNotesPanel /> : tab === "statements" ? <CustomerStatementPanel /> : <SalesReportsPanel />}
  </div>;
}
