import { useMemo, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { RefreshCw } from "lucide-react";
import { useAuth } from "../contexts/AuthContext";

type ActivityRow = {
  customer_party_id: string;
  customer_name: string;
  currency_code: string;
  billed_sales: number | string;
  receipts_collected: number | string;
  credit_notes_issued: number | string;
  outstanding_receivables: number | string;
};
type AgeingRow = {
  customer_party_id: string;
  invoice_id: string;
  invoice_number: string;
  project_id: string | null;
  invoice_date: string;
  due_date: string | null;
  currency_code: string;
  invoice_total: number | string;
  outstanding_amount: number | string;
  ageing_bucket: string;
};
type Project = { id: string; project_code: string; name: string };

const today = () => new Date().toISOString().slice(0, 10);
const money = (value: number | string, currency: string) =>
  new Intl.NumberFormat("en-GH", { style: "currency", currency, minimumFractionDigits: 2, maximumFractionDigits: 2 }).format(Number(value ?? 0));

export default function SalesReportsPanel() {
  const { client, company } = useAuth();
  const [fromDate, setFromDate] = useState(() => today().slice(0, 7) + "-01");
  const [toDate, setToDate] = useState(today());
  const [selectedCustomer, setSelectedCustomer] = useState<string | null>(null);
  const invalidRange = fromDate > toDate;

  const reportQ = useQuery({
    queryKey: ["sales-customer-activity-report", company?.id, fromDate, toDate],
    enabled: Boolean(client && company && !invalidRange),
    queryFn: async () => {
      const { data, error } = await client!.rpc("sales_customer_activity_report", {
        p_company_id: company!.id, p_start_date: fromDate, p_end_date: toDate,
      });
      if (error) throw error;
      return (data ?? []) as ActivityRow[];
    },
  });
  const ageingQ = useQuery({
    queryKey: ["sales-report-customer-ageing", company?.id, selectedCustomer, toDate],
    enabled: Boolean(client && company && selectedCustomer && !invalidRange),
    queryFn: async () => {
      const { data, error } = await client!.rpc("sales_receivables_ageing", {
        p_company_id: company!.id, p_as_of_date: toDate,
      });
      if (error) throw error;
      return ((data ?? []) as AgeingRow[]).filter((row) => row.customer_party_id === selectedCustomer);
    },
  });
  const projectIds = [...new Set((ageingQ.data ?? []).map((row) => row.project_id).filter((id): id is string => Boolean(id)))];
  const projectsQ = useQuery({
    queryKey: ["sales-report-projects", company?.id, projectIds],
    enabled: Boolean(client && company && projectIds.length),
    queryFn: async () => {
      const { data, error } = await client!.from("projects").select("id,project_code,name").eq("company_id", company!.id).in("id", projectIds);
      if (error) throw error;
      return (data ?? []) as Project[];
    },
  });
  const rows = reportQ.data ?? [];
  const totals = useMemo(() => {
    const currencies = [...new Set(rows.map((row) => row.currency_code))];
    return currencies.map((currency) => {
      const group = rows.filter((row) => row.currency_code === currency);
      return {
        currency,
        billed: group.reduce((sum, row) => sum + Number(row.billed_sales), 0),
        collected: group.reduce((sum, row) => sum + Number(row.receipts_collected), 0),
        credits: group.reduce((sum, row) => sum + Number(row.credit_notes_issued), 0),
        outstanding: group.reduce((sum, row) => sum + Number(row.outstanding_receivables), 0),
      };
    });
  }, [rows]);
  const selectedName = rows.find((row) => row.customer_party_id === selectedCustomer)?.customer_name;

  return <section className="sales-workspace-section sales-reports-panel">
    <div className="workspace-heading">
      <div><p className="eyebrow">SALES PERFORMANCE</p><h2>Sales reports</h2>
        <p className="page-subtitle">Review issued customer invoices, posted collections, issued credit notes and outstanding balances. Amounts are kept separate by currency.</p></div>
      <button type="button" className="outline-button" onClick={() => void reportQ.refetch()} disabled={reportQ.isFetching || invalidRange}>
        <RefreshCw size={15} /> {reportQ.isFetching ? "Refreshing…" : "Refresh"}
      </button>
    </div>
    <div className="form-grid sales-report-filters">
      <label>From date<input aria-label="Sales report from date" type="date" value={fromDate} onChange={(event) => setFromDate(event.target.value)} /></label>
      <label>To date<input aria-label="Sales report to date" type="date" value={toDate} onChange={(event) => setToDate(event.target.value)} /></label>
    </div>
    {invalidRange && <div className="form-alert error" role="alert">The start date cannot be after the end date.</div>}
    {reportQ.isLoading ? <p>Loading sales report…</p>
      : reportQ.error ? <div className="form-alert error" role="alert">{(reportQ.error as Error).message}</div>
      : <>{totals.map((total) => <div className="sales-report-currency" key={total.currency}>
        <h3>{total.currency} summary</h3>
        <div className="stat-strip reconciliation-stat-strip">
          <div><span>Billed sales</span><strong>{money(total.billed, total.currency)}</strong></div>
          <div><span>Receipts collected</span><strong>{money(total.collected, total.currency)}</strong></div>
          <div><span>Credit notes issued</span><strong>{money(total.credits, total.currency)}</strong></div>
          <div><span>Outstanding at {toDate}</span><strong>{money(total.outstanding, total.currency)}</strong></div>
        </div>
      </div>)}
      <div className="table-scroll"><table className="data-table">
        <thead><tr><th>Customer</th><th className="numeric">Billed</th><th className="numeric">Collected</th><th className="numeric">Credits</th><th className="numeric">Outstanding</th><th>Details</th></tr></thead>
        <tbody>{rows.map((row) => <tr key={row.customer_party_id + row.currency_code}>
          <td>{row.customer_name}<small>{row.currency_code}</small></td>
          <td className="numeric">{money(row.billed_sales, row.currency_code)}</td>
          <td className="numeric">{money(row.receipts_collected, row.currency_code)}</td>
          <td className="numeric">{money(row.credit_notes_issued, row.currency_code)}</td>
          <td className="numeric">{money(row.outstanding_receivables, row.currency_code)}</td>
          <td><button type="button" className="text-button" onClick={() => setSelectedCustomer(selectedCustomer === row.customer_party_id ? null : row.customer_party_id)}>{selectedCustomer === row.customer_party_id ? "Hide invoices" : "View invoices"}</button></td>
        </tr>)}</tbody>
      </table>{rows.length === 0 && <p className="empty-state">No posted sales activity or outstanding receivables were found for this period.</p>}</div>
      </>}
    {selectedCustomer && <div className="data-panel sales-report-drilldown">
      <div className="workspace-heading"><div><p className="eyebrow">CUSTOMER DRILL-DOWN</p><h3>{selectedName ?? "Customer"} · Open invoices</h3><p className="page-subtitle">Outstanding invoices and their linked projects as at {toDate}.</p></div>
        <button type="button" className="text-button" onClick={() => setSelectedCustomer(null)}>Close</button></div>
      {ageingQ.isLoading ? <p>Loading customer invoices…</p> : ageingQ.error ? <div className="form-alert error" role="alert">{(ageingQ.error as Error).message}</div>
        : <div className="table-scroll"><table className="data-table"><thead><tr><th>Invoice</th><th>Invoice date</th><th>Project</th><th>Ageing</th><th className="numeric">Invoice total</th><th className="numeric">Outstanding</th></tr></thead>
          <tbody>{(ageingQ.data ?? []).map((invoice) => { const project = (projectsQ.data ?? []).find((item) => item.id === invoice.project_id); return <tr key={invoice.invoice_id}>
            <td>{invoice.invoice_number}</td><td>{invoice.invoice_date}</td><td>{project ? project.project_code + " · " + project.name : invoice.project_id ? "Linked project" : "No project"}</td>
            <td>{invoice.ageing_bucket.replaceAll("_", " ")}</td><td className="numeric">{money(invoice.invoice_total, invoice.currency_code)}</td><td className="numeric">{money(invoice.outstanding_amount, invoice.currency_code)}</td>
          </tr>; })}</tbody></table>{(ageingQ.data ?? []).length === 0 && <p className="empty-state">This customer has no outstanding invoices at the selected date.</p>}</div>}
    </div>}
  </section>;
}
