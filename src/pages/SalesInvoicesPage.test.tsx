import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { MemoryRouter } from "react-router-dom";
import SalesInvoicesPage from "./SalesInvoicesPage";

const mocks = vi.hoisted(() => ({ from: vi.fn(), rpc: vi.fn() }));
vi.mock("../contexts/AuthContext", () => ({
  useAuth: () => ({ client: { from: mocks.from, rpc: mocks.rpc }, company: { id: "company-1", base_currency: "GHS" }, permissions: ["sales_invoices.read", "sales_invoices.manage"], roleCode: "accountant" }),
}));
function builder(data: unknown[] = []) {
  const result = { data, error: null }; const b: Record<string, unknown> = {};
  for (const method of ["select", "eq", "order", "in"]) b[method] = vi.fn(() => b);
  b.insert = vi.fn(() => b);
  b.single = vi.fn(() => Promise.resolve({ data: { id: "invoice-1" }, error: null }));
  b.maybeSingle = vi.fn(() => Promise.resolve({ data: null, error: null }));
  b.then = (resolve: (value: typeof result) => unknown, reject?: (reason: unknown) => unknown) => Promise.resolve(result).then(resolve, reject);
  return b;
}
function renderPage(state?: { createdInvoiceId?: string }) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(<MemoryRouter initialEntries={[{ pathname: "/sales-invoicing", state }]}><QueryClientProvider client={queryClient}><SalesInvoicesPage /></QueryClientProvider></MemoryRouter>);
}
describe("sales invoice workspace", () => {
  beforeEach(() => { vi.clearAllMocks(); mocks.from.mockImplementation(() => builder()); mocks.rpc.mockResolvedValue({ data: "JRN-2026-000001", error: null }); });
  it("loads the invoice register from the company-scoped totals view", async () => {
    renderPage();
    expect(screen.getByRole("heading", { name: "Sales Invoices" })).toBeInTheDocument();
    await waitFor(() => expect(mocks.from).toHaveBeenCalledWith("sales_invoice_totals"));
    expect(await screen.findByText("No invoices found")).toBeInTheDocument();
  });
  it("shows register totals and filters invoices by status", async () => {
    mocks.from.mockImplementation((table: string) => {
      if (table === "sales_invoice_totals") return builder([
        { invoice_id: "draft-1", invoice_number: "INV-DRAFT", customer_party_id: "customer-1", project_id: null, title: "Draft work", invoice_date: "2026-12-01", due_date: null, currency_code: "GHS", status: "draft", subtotal: 100, discount_amount: 0, tax_amount: 0, total_amount: 100 },
        { invoice_id: "issued-1", invoice_number: "INV-ISSUED", customer_party_id: "customer-1", project_id: null, title: "Issued work", invoice_date: "2026-12-02", due_date: null, currency_code: "GHS", status: "issued", subtotal: 200, discount_amount: 0, tax_amount: 0, total_amount: 200 },
      ]);
      if (table === "business_parties") return builder([{ id: "customer-1", legal_name: "Test Customer", trading_name: null }]);
      return builder([]);
    });
    renderPage();
    expect(await screen.findByText("INV-DRAFT")).toBeInTheDocument();
    expect(screen.getByText("Total invoices").parentElement).toHaveTextContent("2");
    expect(screen.getByText("Drafts", { selector: "span" }).parentElement).toHaveTextContent("1");
    expect(screen.getByText("Issued", { selector: "span" }).parentElement).toHaveTextContent("1");
    fireEvent.click(screen.getByRole("button", { name: "Issued" }));
    expect(screen.getByText("INV-ISSUED")).toBeInTheDocument();
    expect(screen.queryByText("INV-DRAFT")).not.toBeInTheDocument();
  });

  it("opens the draft invoice form and exposes its first line fields", async () => {
    renderPage();
    await waitFor(() => expect(mocks.from).toHaveBeenCalledWith("sales_invoice_totals"));
    fireEvent.click(screen.getByRole("button", { name: /new invoice/i }));
    expect(screen.getByRole("heading", { name: "Create customer invoice" })).toBeInTheDocument();
    expect(screen.getByLabelText("Customer")).toBeInTheDocument();
    expect(screen.getByLabelText("Description")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Save draft invoice" })).toBeInTheDocument();
  });

  it("opens the converted invoice when navigated from an estimate", async () => {
    mocks.from.mockImplementation((table: string) => {
      if (table === "sales_invoice_totals") return builder([{
        invoice_id: "invoice-1", invoice_number: "INV-0001", customer_party_id: "customer-1",
        project_id: "project-1", title: "Office block construction", invoice_date: "2026-11-29",
        due_date: null, currency_code: "GHS", status: "draft", subtotal: 1000,
        discount_amount: 50, tax_amount: 0, total_amount: 950,
      }]);
      if (table === "business_parties") return builder([{ id: "customer-1", legal_name: "Test Customer", trading_name: null }]);
      if (table === "sales_invoice_items") return builder([{ id: "line-1", line_number: 1, description: "Concrete works", unit: "m3", quantity: 10, unit_rate: 100, line_total: 1000 }]);
      return builder([]);
    });
    renderPage({ createdInvoiceId: "invoice-1" });
    expect(await screen.findByRole("heading", { name: /INV-0001 · Office block construction/i })).toBeInTheDocument();
    expect(await screen.findByText("Concrete works")).toBeInTheDocument();
  });

  it("shows invoice balance and receipt/credit allocation history in the detail view", async () => {
    const queried: string[] = [];
    mocks.from.mockImplementation((table: string) => {
      queried.push(table);
      if (table === "sales_invoice_totals") return builder([{
        invoice_id: "invoice-1", invoice_number: "INV-0001", customer_party_id: "customer-1",
        project_id: null, title: "Test invoice", invoice_date: "2026-11-30",
        due_date: null, currency_code: "GHS", status: "issued", subtotal: 200,
        discount_amount: 0, tax_amount: 0, total_amount: 200,
      }]);
      if (table === "business_parties") return builder([{ id: "customer-1", legal_name: "Test Customer", trading_name: null }]);
      if (table === "sales_invoice_items") return builder([{ id: "line-1", line_number: 1, description: "Concrete works", unit: "m3", quantity: 2, unit_rate: 100, line_total: 200 }]);
      return builder([]);
    });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "INV-0001" }));
    expect(await screen.findByRole("heading", { name: "Payment and credit position" })).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: "Receipt allocations" })).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: "Credit-note applications" })).toBeInTheDocument();
    await waitFor(() => {
      expect(queried).toContain("sales_invoice_balances");
      expect(queried).toContain("sales_receipt_allocations");
      expect(queried).toContain("sales_credit_note_allocations");
    });
  });

  it("issues a draft invoice through the controlled RPC", async () => {
    mocks.from.mockImplementation((table: string) => {
      if (table === "sales_invoice_totals") return builder([{
        invoice_id: "invoice-1", invoice_number: "INV-0001", customer_party_id: "customer-1",
        project_id: null, title: "Test invoice", invoice_date: "2026-11-30",
        due_date: null, currency_code: "GHS", status: "draft", subtotal: 200,
        discount_amount: 0, tax_amount: 0, total_amount: 200,
      }]);
      if (table === "business_parties") return builder([{ id: "customer-1", legal_name: "Test Customer", trading_name: null }]);
      if (table === "sales_invoice_items") return builder([{ id: "line-1", line_number: 1, description: "Concrete works", unit: "m3", quantity: 2, unit_rate: 100, line_total: 200 }]);
      return builder([]);
    });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "INV-0001" }));
    fireEvent.click(await screen.findByRole("button", { name: "Issue invoice" }));
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith("issue_sales_invoice", {
      p_company_id: "company-1", p_invoice_id: "invoice-1",
    }));
    expect(await screen.findByRole("status")).toHaveTextContent("JRN-2026-000001");
  });

  it("cancels an issued invoice only after collecting a reason", async () => {
    mocks.from.mockImplementation((table: string) => {
      if (table === "sales_invoice_totals") return builder([{
        invoice_id: "invoice-1", invoice_number: "INV-0001", customer_party_id: "customer-1",
        project_id: null, title: "Test invoice", invoice_date: "2026-11-30",
        due_date: null, currency_code: "GHS", status: "issued", subtotal: 200,
        discount_amount: 0, tax_amount: 0, total_amount: 200,
      }]);
      if (table === "business_parties") return builder([{ id: "customer-1", legal_name: "Test Customer", trading_name: null }]);
      if (table === "sales_invoice_items") return builder([{ id: "line-1", line_number: 1, description: "Concrete works", unit: "m3", quantity: 2, unit_rate: 100, line_total: 200 }]);
      return builder([]);
    });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "INV-0001" }));
    fireEvent.click(await screen.findByRole("button", { name: "Cancel invoice" }));
    fireEvent.change(screen.getByLabelText("Reason for cancellation"), { target: { value: "Client requested cancellation" } });
    fireEvent.click(screen.getByRole("button", { name: "Confirm cancellation" }));
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith("cancel_sales_invoice", expect.objectContaining({
      p_company_id: "company-1", p_invoice_id: "invoice-1", p_reason: "Client requested cancellation",
    })));
    expect(await screen.findByRole("status")).toHaveTextContent("Invoice cancelled");
  });

});
