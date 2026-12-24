import { useMemo, useState } from "react";
import { FileText, CalendarClock, Printer, Scale } from "lucide-react";
import SupplierPayablesReconciliationPanel from "./SupplierPayablesReconciliationPanel";
import { useQuery } from "@tanstack/react-query";
import { useAuth } from "../contexts/AuthContext";

type Supplier = { id: string; legal_name: string; trading_name: string | null };
type SupplierBillActivity = { bill_id: string; bill_number: string; supplier_invoice_reference: string | null; bill_date: string; currency_code: string; total_amount: number };
type SupplierPaymentActivity = { id: string; payment_number: string; payment_date: string; currency_code: string; amount: number; external_reference: string | null };
type AgeRow = { bill_id: string; bill_number: string; supplier_party_id: string; supplier_name: string; supplier_invoice_reference: string | null; bill_date: string; due_date: string | null; currency_code: string; bill_total: number; allocated_payments: number; outstanding_amount: number; days_past_due: number; ageing_bucket: string; not_due_amount: number; days_1_30_amount: number; days_31_60_amount: number; days_61_90_amount: number; over_90_amount: number };
type StatementEntry = { id: string; date: string; reference: string; description: string; kind: "bill" | "payment"; debit: number; credit: number; currency: string };

const today = () => new Date().toISOString().slice(0, 10);
const money = (value: number, currency: string) => new Intl.NumberFormat("en-GH", { style: "currency", currency, minimumFractionDigits: 2, maximumFractionDigits: 2 }).format(Number(value || 0));
const startOfMonth = () => today().slice(0, 7) + "-01";

export default function SupplierStatementsPage() {
  const { client, company, permissions, roleCode } = useAuth();
  const canReadBills = permissions.includes("supplier_bills.read") || ["owner", "admin", "accountant", "procurement_officer", "project_manager", "viewer"].includes(roleCode ?? "");
  const canReadPayments = permissions.includes("supplier_payments.read") || ["owner", "admin", "accountant", "procurement_officer", "project_manager", "viewer"].includes(roleCode ?? "");
  const [tab, setTab] = useState<"statement" | "ageing" | "reconciliation">("statement");
  const [supplierId, setSupplierId] = useState("");
  const [fromDate, setFromDate] = useState(startOfMonth);
  const [toDate, setToDate] = useState(today);
  const [asOfDate, setAsOfDate] = useState(today);
  const [currencyFilter, setCurrencyFilter] = useState("all");

  const suppliersQ = useQuery({
    queryKey: ["supplier-statements-suppliers", company?.id],
    enabled: Boolean(client && company && canReadBills && canReadPayments),
    queryFn: async () => {
      const { data, error } = await client!.from("business_parties").select("id,legal_name,trading_name").eq("company_id", company!.id).eq("is_supplier", true).eq("status", "active").order("legal_name");
      if (error) throw error;
      return (data ?? []) as Supplier[];
    },
  });

  const statementQ = useQuery({
    queryKey: ["supplier-statement-activity", company?.id, supplierId],
    enabled: Boolean(client && company && supplierId && tab === "statement" && canReadBills && canReadPayments),
    queryFn: async () => {
      const [bills, payments] = await Promise.all([
        client!.from("supplier_bill_totals").select("bill_id,bill_number,supplier_party_id,supplier_invoice_reference,bill_date,due_date,currency_code,status,total_amount").eq("company_id", company!.id).eq("supplier_party_id", supplierId).eq("status", "posted"),
        client!.from("supplier_payments").select("id,payment_number,supplier_party_id,payment_date,currency_code,amount,status,external_reference").eq("company_id", company!.id).eq("supplier_party_id", supplierId).eq("status", "posted"),
      ]);
      if (bills.error) throw bills.error;
      if (payments.error) throw payments.error;
      const billRows = (bills.data ?? []) as SupplierBillActivity[];
      const paymentRows = (payments.data ?? []) as SupplierPaymentActivity[];
      const entries: StatementEntry[] = [
        ...billRows.map((b) => ({ id: b.bill_id, date: b.bill_date, reference: b.bill_number, description: b.supplier_invoice_reference ? `Supplier invoice: ${b.supplier_invoice_reference}` : "Supplier bill", kind: "bill" as const, debit: Number(b.total_amount), credit: 0, currency: b.currency_code })),
        ...paymentRows.map((p) => ({ id: p.id, date: p.payment_date, reference: p.payment_number, description: p.external_reference ? `Supplier payment · ${p.external_reference}` : "Supplier payment", kind: "payment" as const, debit: 0, credit: Number(p.amount), currency: p.currency_code })),
      ];
      return entries.sort((a, b) => a.date.localeCompare(b.date) || a.reference.localeCompare(b.reference));
    },
  });

  const ageingQ = useQuery({
    queryKey: ["supplier-payables-ageing", company?.id, asOfDate],
    enabled: Boolean(client && company && tab === "ageing" && canReadBills && canReadPayments),
    queryFn: async () => {
      const { data, error } = await client!.rpc("supplier_payables_ageing", { p_company_id: company!.id, p_as_of_date: asOfDate });
      if (error) throw error;
      return (data ?? []) as AgeRow[];
    },
  });

  const selectedSupplier = (suppliersQ.data ?? []).find((s) => s.id === supplierId);
  const entries = useMemo(() => statementQ.data ?? [], [statementQ.data]);
  const statementGroups = useMemo(() => {
    const currencies = [...new Set(entries.map((e) => e.currency))];
    return currencies.map((currency) => {
      const opening = entries.filter((e) => e.currency === currency && e.date < fromDate).reduce((sum, e) => sum + e.debit - e.credit, 0);
      let balance = opening;
      const rows = entries.filter((e) => e.currency === currency && e.date >= fromDate && e.date <= toDate).map((e) => {
        balance += e.debit - e.credit;
        return { ...e, balance };
      });
      return { currency, opening, rows, closing: balance };
    });
  }, [entries, fromDate, toDate]);

  const ageRows = (ageingQ.data ?? []).filter((row) => (!supplierId || row.supplier_party_id === supplierId) && (currencyFilter === "all" || row.currency_code === currencyFilter));
  const ageCurrencies = [...new Set((ageingQ.data ?? []).map((r) => r.currency_code))];
  const invalidRange = fromDate > toDate;

  if (!canReadBills || !canReadPayments) return <div className="page-content"><div className="form-alert error" role="alert">You need supplier bill and supplier payment read permissions to view complete supplier statements and payable ageing.</div></div>;

  return <div className="page-content supplier-statements-page">
    <div className="welcome-row">
      <div><p className="eyebrow">SUPPLIER ACCOUNTS</p><h1>Supplier Statements & Payable Ageing</h1><p className="page-subtitle">Review supplier account activity and outstanding bills by due date.</p></div>
      <div className="module-title-icon"><FileText size={21}/></div>
    </div>
    <div className="filter-tabs" role="tablist" aria-label="Supplier reports">
      <button type="button" role="tab" aria-selected={tab === "statement"} className={tab === "statement" ? "selected" : ""} onClick={() => setTab("statement")}><FileText size={14}/> Supplier statements</button>
      <button type="button" role="tab" aria-selected={tab === "ageing"} className={tab === "ageing" ? "selected" : ""} onClick={() => setTab("ageing")}><CalendarClock size={14}/> Payable ageing</button>
      <button type="button" role="tab" aria-selected={tab === "reconciliation"} className={tab === "reconciliation" ? "selected" : ""} onClick={() => setTab("reconciliation")}><Scale size={14}/> GL reconciliation</button>
    </div>
    {suppliersQ.error && <div className="form-alert error" role="alert">{(suppliersQ.error as Error).message}</div>}
    {tab === "statement" ? <section className="data-panel supplier-report-panel">
      <div className="form-grid">
        <label>Supplier<select value={supplierId} onChange={(e) => setSupplierId(e.target.value)}><option value="">Select supplier</option>{(suppliersQ.data ?? []).map((s) => <option key={s.id} value={s.id}>{s.legal_name}</option>)}</select></label>
        <label>From date<input type="date" value={fromDate} onChange={(e) => setFromDate(e.target.value)}/></label>
        <label>To date<input type="date" value={toDate} onChange={(e) => setToDate(e.target.value)}/></label>
      </div>
      {invalidRange && <div className="form-alert error" role="alert">The start date must be on or before the end date.</div>}
      {supplierId && !invalidRange && statementQ.isLoading && <p>Preparing supplier statement…</p>}
      {statementQ.error && <div className="form-alert error" role="alert">{(statementQ.error as Error).message}</div>}
      {supplierId && !invalidRange && !statementQ.isLoading && !statementQ.error && <div className="statement-print-area">
        <div className="detail-heading"><div><p className="eyebrow">STATEMENT OF ACCOUNT</p><h2>{selectedSupplier?.legal_name ?? "Supplier"}</h2><p>{fromDate} to {toDate}</p></div><button type="button" className="outline-button" onClick={() => window.print()}><Printer size={14}/> Print statement</button></div>
        {statementGroups.map((group) => <div key={group.currency} className="statement-currency-group">
          <div className="invoice-total"><span>Opening balance</span><strong>{money(group.opening, group.currency)}</strong><span>Closing balance</span><strong>{money(group.closing, group.currency)}</strong></div>
          <div className="table-scroll"><table className="data-table"><thead><tr><th>Date</th><th>Reference</th><th>Description</th><th className="numeric">Bills</th><th className="numeric">Payments</th><th className="numeric">Balance</th></tr></thead><tbody>
            {group.rows.map((entry) => <tr key={entry.kind + entry.id}><td>{entry.date}</td><td>{entry.reference}</td><td>{entry.description}</td><td className="numeric">{entry.debit ? money(entry.debit, group.currency) : "—"}</td><td className="numeric">{entry.credit ? money(entry.credit, group.currency) : "—"}</td><td className="numeric">{money(entry.balance, group.currency)}</td></tr>)}
            {!group.rows.length && <tr><td colSpan={6}>No transactions in this period.</td></tr>}
          </tbody></table></div>
        </div>)}
        {!statementGroups.length && <p className="empty-state">No posted bills or payments were found for this supplier.</p>}
        <p className="page-subtitle">Payments are shown once on the date posted. Bill allocations are settlement details and are not counted again as separate statement transactions.</p>
      </div>}
    </section> : tab === "ageing" ? <section className="data-panel supplier-report-panel">
      <div className="form-grid">
        <label>As at date<input type="date" value={asOfDate} onChange={(e) => setAsOfDate(e.target.value)}/></label>
        <label>Supplier filter<select value={supplierId} onChange={(e) => setSupplierId(e.target.value)}><option value="">All suppliers</option>{(suppliersQ.data ?? []).map((s) => <option key={s.id} value={s.id}>{s.legal_name}</option>)}</select></label>
        <label>Currency<select value={currencyFilter} onChange={(e) => setCurrencyFilter(e.target.value)}><option value="all">All currencies</option>{ageCurrencies.map((currency) => <option key={currency} value={currency}>{currency}</option>)}</select></label>
      </div>
      {ageingQ.isLoading && <p>Calculating payable ageing…</p>}
      {ageingQ.error && <div className="form-alert error" role="alert">{(ageingQ.error as Error).message}</div>}
      {!ageingQ.isLoading && !ageingQ.error && <div>
        <div className="detail-heading"><div><p className="eyebrow">ACCOUNTS PAYABLE</p><h2>Outstanding supplier bills</h2><p>Balances as at {asOfDate}. Only posted bills and payments effective by this date are included.</p></div></div>
        {ageCurrencies.filter((c) => currencyFilter === "all" || c === currencyFilter).map((currency) => {
          const rows = ageRows.filter((r) => r.currency_code === currency);
          const total = (field: keyof AgeRow) => rows.reduce((sum, r) => sum + Number(r[field] ?? 0), 0);
          const unappliedCredits = rows.filter((r) => r.ageing_bucket === "supplier_credit").reduce((sum, r) => sum + Math.abs(Number(r.outstanding_amount)), 0);
          return <div key={currency} className="statement-currency-group">
            <h3>{currency} payable summary</h3>
            <div className="stat-strip">
              <div><span>Not due</span><strong>{money(total("not_due_amount"), currency)}</strong></div>
              <div><span>1–30 days</span><strong>{money(total("days_1_30_amount"), currency)}</strong></div>
              <div><span>31–60 days</span><strong>{money(total("days_31_60_amount"), currency)}</strong></div>
              <div><span>61–90 days</span><strong>{money(total("days_61_90_amount"), currency)}</strong></div>
              <div><span>Over 90 days</span><strong>{money(total("over_90_amount"), currency)}</strong></div>
              <div><span>Unapplied credits</span><strong>{money(unappliedCredits, currency)}</strong></div>
              <div><span>Net payable</span><strong>{money(total("outstanding_amount"), currency)}</strong></div>
            </div>
            <div className="table-scroll"><table className="data-table"><thead><tr><th>Supplier</th><th>Bill</th><th>Bill date</th><th>Due date</th><th>Days overdue</th><th>Age band</th><th className="numeric">Bill total</th><th className="numeric">Paid</th><th className="numeric">Outstanding</th></tr></thead><tbody>
              {rows.map((r) => {
                const isCredit = r.ageing_bucket === "supplier_credit";
                return <tr key={r.bill_id ?? r.bill_number}><td>{r.supplier_name}</td><td>{isCredit ? "Unapplied payment credit" : r.bill_number}{r.supplier_invoice_reference ? <small>{r.supplier_invoice_reference}</small> : null}{isCredit ? <small>{r.bill_number}</small> : null}</td><td>{r.bill_date}</td><td>{r.due_date ?? "—"}</td><td>{isCredit ? "—" : r.days_past_due}</td><td><span className="status-pill">{isCredit ? "supplier credit" : r.ageing_bucket.replaceAll("_", " ")}</span></td><td className="numeric">{isCredit ? "—" : money(r.bill_total, currency)}</td><td className="numeric">{isCredit ? "—" : money(r.allocated_payments, currency)}</td><td className="numeric"><strong>{money(r.outstanding_amount, currency)}</strong></td></tr>;
              })}
              {!rows.length && <tr><td colSpan={9}>No outstanding bills in this currency.</td></tr>}
            </tbody></table></div>
          </div>;
        })}
        {!ageRows.length && <p className="empty-state">No outstanding supplier bills were found for the selected date and filters.</p>}
      </div>}
    </section> : <SupplierPayablesReconciliationPanel />}
  </div>;
}
