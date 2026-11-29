import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { MemoryRouter } from "react-router-dom";
import SalesInvoicesPage from "./SalesInvoicesPage";

const mocks = vi.hoisted(() => ({ from: vi.fn() }));
vi.mock("../contexts/AuthContext", () => ({
  useAuth: () => ({ client: { from: mocks.from }, company: { id: "company-1", base_currency: "GHS" }, permissions: ["sales_invoices.read", "sales_invoices.manage"], roleCode: "accountant" }),
}));
function builder(data: unknown[] = []) {
  const result = { data, error: null }; const b: Record<string, unknown> = {};
  for (const method of ["select", "eq", "order"]) b[method] = vi.fn(() => b);
  b.insert = vi.fn(() => b);
  b.single = vi.fn(() => Promise.resolve({ data: { id: "invoice-1" }, error: null }));
  b.then = (resolve: (value: typeof result) => unknown, reject?: (reason: unknown) => unknown) => Promise.resolve(result).then(resolve, reject);
  return b;
}
function renderPage(state?: { createdInvoiceId?: string }) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(<MemoryRouter initialEntries={[{ pathname: "/sales-invoicing", state }]}><QueryClientProvider client={queryClient}><SalesInvoicesPage /></QueryClientProvider></MemoryRouter>);
}
describe("sales invoice workspace", () => {
  beforeEach(() => { vi.clearAllMocks(); mocks.from.mockImplementation(() => builder()); });
  it("loads the invoice register from the company-scoped totals view", async () => {
    renderPage();
    expect(screen.getByRole("heading", { name: "Sales Invoices" })).toBeInTheDocument();
    await waitFor(() => expect(mocks.from).toHaveBeenCalledWith("sales_invoice_totals"));
    expect(await screen.findByText("No invoices found")).toBeInTheDocument();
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
});
