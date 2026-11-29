import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { beforeEach, describe, expect, it, vi } from "vitest";
import EstimatesPage from "./EstimatesPage";

const mocks = vi.hoisted(() => ({
  from: vi.fn(),
  rpc: vi.fn(),
  navigate: vi.fn(),
}));

vi.mock("../contexts/AuthContext", () => ({
  useAuth: () => ({
    client: { from: mocks.from, rpc: mocks.rpc },
    company: { id: "company-1", base_currency: "GHS" },
    roleCode: "accountant",
    permissions: ["sales_invoices.read", "sales_invoices.manage"],
  }),
}));

vi.mock("react-router-dom", async (importOriginal) => {
  const actual = await importOriginal<typeof import("react-router-dom")>();
  return { ...actual, useNavigate: () => mocks.navigate };
});

const estimate = {
  id: "estimate-1",
  estimate_number: "EST-0001",
  revision_number: 1,
  title: "Office block construction",
  status: "approved",
  issue_date: "2026-11-20",
  valid_until: "2026-12-20",
  customer_party_id: "customer-1",
  project_id: "project-1",
  project_contract_id: "contract-1",
  scope_notes: "Approved scope",
  subtotal: 1000,
  discount_amount: 50,
  tax_amount: 0,
  total_amount: 950,
  currency_code: "GHS",
};

const tableData: Record<string, unknown[]> = {
  business_parties: [{ id: "customer-1", legal_name: "Test Customer", trading_name: null }],
  projects: [{ id: "project-1", project_code: "PRJ-001", name: "Office Block", customer_party_id: "customer-1", currency_code: "GHS" }],
  project_contracts: [{ id: "contract-1", contract_ref: "CON-001", title: "Main Contract", project_id: "project-1", customer_party_id: "customer-1" }],
  estimate_totals: [estimate],
  estimate_sections: [{ id: "section-1", section_number: 1, title: "General works", description: null, sort_order: 1 }],
  estimate_items: [{ id: "item-1", section_id: "section-1", item_number: "1.1", description: "Concrete works", unit: "m3", quantity: 10, unit_rate: 100, line_total: 1000, item_type: "work", sort_order: 1 }],
};

function builder(table: string) {
  const result = { data: tableData[table] ?? [], error: null };
  const query: Record<string, unknown> = {};
  for (const method of ["select", "eq", "order", "limit", "insert", "update", "delete"]) {
    query[method] = vi.fn(() => query);
  }
  query.then = (resolve: (value: typeof result) => unknown, reject?: (reason: unknown) => unknown) =>
    Promise.resolve(result).then(resolve, reject);
  return query;
}

function renderPage() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(
    <QueryClientProvider client={queryClient}>
      <EstimatesPage />
    </QueryClientProvider>,
  );
}

describe("approved estimate invoice conversion", () => {
  beforeEach(() => {
    tableData.estimate_totals = [estimate];
    vi.clearAllMocks();
    mocks.from.mockImplementation((table: string) => builder(table));
    mocks.rpc.mockResolvedValue({ data: "invoice-1", error: null });
    vi.spyOn(window, "confirm").mockReturnValue(true);
  });

  it("converts an approved estimate through the controlled RPC and opens Sales Invoices", async () => {
    renderPage();

    fireEvent.click(await screen.findByRole("button", { name: /open/i }));
    expect((await screen.findAllByRole("heading", { name: "Office block construction" })).length).toBeGreaterThan(0);

    fireEvent.click(screen.getByRole("button", { name: /convert to invoice draft/i }));

    await waitFor(() => {
      expect(mocks.rpc).toHaveBeenCalledWith("convert_approved_estimate_to_invoice", {
        p_company_id: "company-1",
        p_estimate_id: "estimate-1",
      });
    });
    await waitFor(() => {
      expect(mocks.navigate).toHaveBeenCalledWith("/sales-invoicing", {
        state: { createdInvoiceId: "invoice-1" },
      });
    });
  });

  it("does not offer conversion for an estimate that is not approved", async () => {
    tableData.estimate_totals = [{ ...estimate, status: "draft" }];
    renderPage();

    fireEvent.click(await screen.findByRole("button", { name: /open/i }));
    expect((await screen.findAllByRole("heading", { name: "Office block construction" })).length).toBeGreaterThan(0);
    expect(screen.queryByRole("button", { name: /convert to invoice draft/i })).not.toBeInTheDocument();
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("shows a conversion error without navigating away", async () => {
    mocks.rpc.mockResolvedValue({
      data: null,
      error: { message: "Only approved estimates can be converted to an invoice" },
    });
    renderPage();

    fireEvent.click(await screen.findByRole("button", { name: /open/i }));
    fireEvent.click(await screen.findByRole("button", { name: /convert to invoice draft/i }));

    expect(await screen.findByRole("alert")).toHaveTextContent("Only approved estimates can be converted to an invoice");
    expect(mocks.navigate).not.toHaveBeenCalled();
  });
});
