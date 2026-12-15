import { useMemo, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { useAuth } from "../contexts/AuthContext";

type Customer = { id: string; legal_name: string; trading_name: string | null };
type Entry = { id: string; date: string; reference: string; description: string; kind: "invoice" | "receipt" | "credit"; debit: number; credit: number; currency: string };
const dateToday = () => new Date().toISOString().slice(0, 10);
const money = (value: number, currency: string) => new Intl.NumberFormat("en-GH", { style: "currency", currency, minimumFractionDigits: 2 }).format(Number(value || 0));

export default function CustomerStatementPanel() {
  const { client, company } = useAuth();
  const [customerId, setCustomerId] = useState("");
  const [fromDate, setFromDate] = useState(() => dateToday().slice(0, 7) + "-01");
  const [toDate, setToDate] = useState(dateToday());
  const customersQ = useQuery({
    queryKey: ["sales-statement-customers", company?.id],
    enabled: Boolean(client && company),
    queryFn: async () => {
      const { data, error } = await client!.from("business_parties").select("id,legal_name,trading_name").eq("company_id", company!.id).eq("is_customer", true).eq("status", "active").order("legal_name");
      if (error) throw error; return (data ?? []) as Customer[];
    },
  });
  const statementQ = useQuery({
    queryKey: ["sales-customer-statement-source", company?.id, customerId],
    enabled: Boolean(client && company && customerId),
    queryFn: async () => {
      const [invoices, receipts, credits] = await Promise.all([
        client!.from("sales_invoice_totals").select("invoice_id,invoice_number,title,invoice_date,currency_code,status,total_amount").eq("company_id", company!.id).eq("customer_party_id", customerId).eq("status", "issued"),
        client!.from("sales_receipts").select("id,receipt_number,receipt_date,currency_code,status,amount,external_reference").eq("company_id", company!.id).eq("customer_party_id", customerId).eq("status", "posted"),
        client!.from("sales_credit_note_totals").select("credit_note_id,credit_note_number,credit_note_date,currency_code,status,total_amount,reason").eq("company_id", company!.id).eq("customer_party_id", customerId).eq("status", "issued"),
      ]);
      if (invoices.error) throw invoices.error;
      if (receipts.error) throw receipts.error;
      if (credits.error) throw credits.error;
      const entries: Entry[] = [
        ...(invoices.data ?? []).map((x) => ({ id: x.invoice_id, date: x.invoice_date, reference: x.invoice_number, description: x.title, kind: "invoice" as const, debit: Number(x.total_amount), credit: 0, currency: x.currency_code })),
        ...(receipts.data ?? []).map((x) => ({ id: x.id, date: x.receipt_date, reference: x.receipt_number, description: x.external_reference || "Customer receipt", kind: "receipt" as const, debit: 0, credit: Number(x.amount), currency: x.currency_code })),
        ...(credits.data ?? []).map((x) => ({ id: x.credit_note_id, date: x.credit_note_date, reference: x.credit_note_number, description: x.reason || "Customer credit note", kind: "credit" as const, debit: 0, credit: Number(x.total_amount), currency: x.currency_code })),
      ];
      return entries.sort((a, b) => a.date.localeCompare(b.date) || a.reference.localeCompare(b.reference));
    },
  });
  const entries = statementQ.data ?? [];
  const currencies = [...new Set(entries.map((entry) => entry.currency))];
  const selectedCustomer = (customersQ.data ?? []).find((customer) => customer.id === customerId);
  const byCurrency = useMemo(() => currencies.map((currency) => {
    const before = entries.filter((entry) => entry.currency === currency && entry.date < fromDate);
    const period = entries.filter((entry) => entry.currency === currency && entry.date >= fromDate && entry.date <= toDate);
    const opening = before.reduce((balance, entry) => balance + entry.debit - entry.credit, 0);
    let running = opening;
    const rows = period.map((entry) => {
      running += entry.debit - entry.credit;
      return { ...entry, balance: running };
    });
    return { currency, opening, rows, closing: running };
  }), [entries, currencies, fromDate, toDate]);
  const invalidRange = fromDate > toDate;
  return <section className="sales-workspace-section customer-statement-panel">
    <div className="workspace-heading"><div><p className="eyebrow">CUSTOMER ACCOUNT</p><h2>Customer statements</h2><p className="page-subtitle">Review invoices, posted receipts and issued credit notes in date order. Allocations are shown as settlement detail, not counted twice as separate transactions.</p></div></div>
    <div className="form-grid">
      <label>Customer<select value={customerId} onChange={(event) => setCustomerId(event.target.value)}><option value="">Select customer</option>{(customersQ.data ?? []).map((customer) => <option key={customer.id} value={customer.id}>{customer.legal_name}</option>)}</select></label>
      <label>From date<input type="date" value={fromDate} onChange={(event) => setFromDate(event.target.value)} /></label>
      <label>To date<input type="date" value={toDate} onChange={(event) => setToDate(event.target.value)} /></label>
    </div>
    {invalidRange && <div className="form-alert error" role="alert">The start date must be on or before the end date.</div>}
    {customerId && !invalidRange && statementQ.isLoading && <p>Preparing customer statement…</p>}
    {customerId && statementQ.error && <div className="form-alert error" role="alert">{(statementQ.error as Error).message}</div>}
    {customerId && !invalidRange && !statementQ.isLoading && !statementQ.error && <div className="statement-print-area">
      <div className="detail-heading"><div><p className="eyebrow">STATEMENT OF ACCOUNT</p><h3>{selectedCustomer?.legal_name ?? "Customer"}</h3><p>{fromDate} to {toDate}</p></div><button type="button" className="outline-button" onClick={() => window.print()}>Print statement</button></div>
      {byCurrency.map((group) => <div key={group.currency} className="statement-currency-group">
        <div className="invoice-total"><span>Opening balance</span><strong>{money(group.opening, group.currency)}</strong><span>Closing balance</span><strong>{money(group.closing, group.currency)}</strong></div>
        <div className="table-scroll"><table className="data-table"><thead><tr><th>Date</th><th>Reference</th><th>Description</th><th className="numeric">Debit</th><th className="numeric">Credit</th><th className="numeric">Balance</th></tr></thead><tbody>
          {group.rows.map((entry) => <tr key={entry.kind + entry.id}><td>{entry.date}</td><td>{entry.reference}</td><td>{entry.description}</td><td className="numeric">{entry.debit ? money(entry.debit, group.currency) : "—"}</td><td className="numeric">{entry.credit ? money(entry.credit, group.currency) : "—"}</td><td className="numeric">{money(entry.balance, group.currency)}</td></tr>)}
          {group.rows.length === 0 && <tr><td colSpan={6}>No transactions in this period.</td></tr>}
        </tbody></table></div>
      </div>)}
      {byCurrency.length === 0 && <p className="empty-state">No issued invoices, posted receipts or issued credit notes were found for this customer.</p>}
    </div>}
  </section>;
}
