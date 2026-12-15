import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { MemoryRouter } from "react-router-dom";
import SalesWorkspacePage from "./SalesWorkspacePage";

const mocks = vi.hoisted(() => ({ from: vi.fn(), rpc: vi.fn() }));
vi.mock("../contexts/AuthContext", () => ({
  useAuth: () => ({
    client: { from: mocks.from, rpc: mocks.rpc },
    company: { id: "company-1", base_currency: "GHS" },
    permissions: ["sales_invoices.read", "sales_invoices.manage", "sales_receipts.read", "sales_receipts.manage", "sales_receipts.post", "sales_receipts.allocate", "sales_credit_notes.read", "sales_credit_notes.manage", "sales_credit_notes.issue", "sales_credit_notes.apply"],
    roleCode: "accountant",
  }),
}));
function builder(data: unknown[] = []) {
  const result = { data, error: null };
  const b: Record<string, unknown> = {};
  for (const method of ["select", "eq", "order", "gt"]) b[method] = vi.fn(() => b);
  b.insert = vi.fn(() => b);
  b.single = vi.fn(() => Promise.resolve({ data: { id: "new-record" }, error: null }));
  b.then = (resolve: (value: typeof result) => unknown, reject?: (reason: unknown) => unknown) => Promise.resolve(result).then(resolve, reject);
  return b;
}
function renderPage() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(<MemoryRouter><QueryClientProvider client={queryClient}><SalesWorkspacePage /></QueryClientProvider></MemoryRouter>);
}
describe("sales and invoicing workspace", () => {
  beforeEach(() => { vi.clearAllMocks(); mocks.from.mockImplementation(() => builder()); });
  it("keeps the existing invoice workspace as the default tab", async () => {
    renderPage();
    expect(screen.getByRole("tab", { name: /invoices/i })).toHaveAttribute("aria-selected", "true");
    await waitFor(() => expect(mocks.from).toHaveBeenCalledWith("sales_invoice_totals"));
    expect(await screen.findByRole("heading", { name: "Sales Invoices" })).toBeInTheDocument();
    expect(screen.queryByText("\\n")).not.toBeInTheDocument();
    expect(screen.getByRole("tablist", { name: "Sales and invoicing sections" })).toHaveClass("sales-workspace-tabs");
  });
  it("opens receipt and customer balance workflows", async () => {
    renderPage();
    fireEvent.click(screen.getByRole("tab", { name: /receipts & balances/i }));
    expect(await screen.findByRole("heading", { name: "Customer receipts" })).toBeInTheDocument();
    await waitFor(() => expect(mocks.from).toHaveBeenCalledWith("sales_receipt_balances"));
    expect(mocks.from).toHaveBeenCalledWith("sales_customer_receivable_balances");
  });
  it("opens the credit-note workflow and loads credit-note balances", async () => {
    renderPage();
    fireEvent.click(screen.getByRole("tab", { name: /credit notes/i }));
    expect(await screen.findByRole("heading", { name: "Customer credit notes" })).toBeInTheDocument();
    await waitFor(() => expect(mocks.from).toHaveBeenCalledWith("sales_credit_note_balances"));
  });
  it("opens receipt entry as a popup dialog", async () => {
    renderPage();
    fireEvent.click(screen.getByRole("tab", { name: /receipts & balances/i }));
    fireEvent.click(await screen.findByRole("button", { name: /record receipt/i }));
    expect(await screen.findByRole("dialog", { name: /record customer receipt/i })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /save receipt draft/i })).toBeInTheDocument();
  });
  it("opens credit-note entry as a popup dialog", async () => {
    renderPage();
    fireEvent.click(screen.getByRole("tab", { name: /credit notes/i }));
    fireEvent.click(await screen.findByRole("button", { name: /new credit note/i }));
    expect(await screen.findByRole("dialog", { name: /create credit note/i })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /save credit note draft/i })).toBeInTheDocument();
  });

});