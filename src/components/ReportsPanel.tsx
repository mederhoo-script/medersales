"use client";

import { useEffect, useMemo, useState } from "react";
import { Download, RefreshCw } from "lucide-react";
import { supabase } from "@/lib/supabase";

type DailySales = { date: string; sales: number; transactions: number };
type TopProduct = { product_id: string; product_name: string; quantity_sold: number; revenue: number };
type ReportData = {
  from_date: string;
  to_date: string;
  timezone: string;
  sales_total: number;
  sales_count: number;
  amount_collected: number;
  outstanding_balance: number;
  expenses_total: number;
  expense_count: number;
  refunds_total: number;
  refund_count: number;
  cost_of_goods_sold: number;
  gross_profit: number;
  net_profit: number;
  daily_sales: DailySales[];
  top_products: TopProduct[];
};

const money = (value: number, currency: string) =>
  new Intl.NumberFormat("en-NG", { style: "currency", currency: currency || "NGN", maximumFractionDigits: 2 }).format(Number(value || 0));

function dateInTimezone(timezone: string) {
  try {
    return new Intl.DateTimeFormat("en-CA", { timeZone: timezone }).format(new Date());
  } catch {
    return new Intl.DateTimeFormat("en-CA", { timeZone: "Africa/Lagos" }).format(new Date());
  }
}

function shiftDate(value: string, days: number) {
  const date = new Date(value + "T00:00:00.000Z");
  date.setUTCDate(date.getUTCDate() + days);
  return date.toISOString().slice(0, 10);
}

function csvCell(value: string | number) {
  let text = String(value ?? "");
  if (/^[=+\-@\t\r]/.test(text)) text = "'" + text;
  return '"' + text.replace(/"/g, '""') + '"';
}

export function ReportsPanel({ businessId, timezone, currency }: { businessId: string; timezone: string; currency: string }) {
  const today = dateInTimezone(timezone);
  const [fromDate, setFromDate] = useState(() => shiftDate(today, -29));
  const [toDate, setToDate] = useState(() => today);
  const [report, setReport] = useState<ReportData | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [refreshNonce, setRefreshNonce] = useState(0);

  useEffect(() => {
    const end = dateInTimezone(timezone);
    setFromDate(shiftDate(end, -29));
    setToDate(end);
  }, [businessId, timezone]);

  useEffect(() => {
    if (!businessId || !fromDate || !toDate || fromDate > toDate) {
      setReport(null);
      return;
    }
    let active = true;
    setLoading(true);
    setError("");
    setReport(null);
    void (async () => {
      try {
        const { data, error: queryError } = await supabase().rpc("get_business_report", {
          p_business_id: businessId,
          p_from_date: fromDate,
          p_to_date: toDate,
        });
        if (queryError) throw queryError;
        if (active) setReport(data as ReportData);
      } catch (cause: unknown) {
        if (!active) return;
        setReport(null);
        setError(cause instanceof Error ? cause.message : "Could not load this report.");
      } finally {
        if (active) setLoading(false);
      }
    })();
    return () => {
      active = false;
    };
  }, [businessId, fromDate, toDate, refreshNonce]);

  const maxDailySales = useMemo(
    () => Math.max(1, ...(report?.daily_sales || []).map((day) => Number(day.sales))),
    [report],
  );

  const setPreset = (preset: "today" | "7d" | "30d" | "month") => {
    const end = dateInTimezone(timezone);
    setToDate(end);
    if (preset === "today") setFromDate(end);
    else if (preset === "7d") setFromDate(shiftDate(end, -6));
    else if (preset === "30d") setFromDate(shiftDate(end, -29));
    else setFromDate(end.slice(0, 8) + "01");
  };

  const exportCsv = () => {
    if (!report) return;
    const rows: Array<Array<string | number>> = [
      ["MederSales business report"],
      ["From", report.from_date],
      ["To", report.to_date],
      ["Timezone", report.timezone],
      ["Currency", currency],
      [],
      ["Metric", "Value"],
      ["Sales", report.sales_total],
      ["Transactions", report.sales_count],
      ["Gross payments received", report.amount_collected],
      ["Outstanding balance", report.outstanding_balance],
      ["Cost of goods sold", report.cost_of_goods_sold],
      ["Gross profit", report.gross_profit],
      ["Expenses", report.expenses_total],
      ["Net profit", report.net_profit],
      ["Refunds recorded", report.refunds_total],
      ["Net cash received after refunds", report.amount_collected - report.refunds_total],
      [],
      ["Daily sales"],
      ["Date", "Sales", "Transactions"],
      ...report.daily_sales.map((day) => [day.date, day.sales, day.transactions]),
      [],
      ["Top products"],
      ["Product", "Quantity sold", "Gross item sales before order discount"],
      ...report.top_products.map((product) => [product.product_name, product.quantity_sold, product.revenue]),
    ];
    const csv = rows.map((row) => row.map((cell) => csvCell(cell)).join(",")).join("\r\n");
    const url = URL.createObjectURL(new Blob(["\uFEFF", csv], { type: "text/csv;charset=utf-8" }));
    const anchor = document.createElement("a");
    anchor.href = url;
    anchor.download = `medersales-report-${report.from_date}-to-${report.to_date}.csv`;
    document.body.appendChild(anchor);
    anchor.click();
    anchor.remove();
    window.setTimeout(() => URL.revokeObjectURL(url), 1000);
  };

  const metrics = report
    ? [
        ["Sales", money(report.sales_total,currency), `${report.sales_count} completed transactions`],
        ["Net cash received", money(report.amount_collected - report.refunds_total,currency), "Gross payment receipts less refunds in this period"],
        ["Outstanding", money(report.outstanding_balance,currency), "Unpaid and partially paid balances"],
        ["Cost of goods sold", money(report.cost_of_goods_sold,currency), "Recorded product purchase costs"],
        ["Gross profit", money(report.gross_profit,currency), "Sales less cost of goods sold"],
        ["Expenses", money(report.expenses_total,currency), `${report.expense_count} expense records`],
        ["Net profit", money(report.net_profit,currency), "Gross profit less recorded expenses"],
        ["Refunds", money(report.refunds_total,currency), `${report.refund_count} refunds recorded in this period`],
      ]
    : [];

  return (
    <div className="reports-workspace">
      <section className="panel reports-filter-panel">
        <div className="reports-filter-heading">
          <div>
            <h2>Business performance</h2>
            <p>Complete totals from your records, using {timezone || "Africa/Lagos"} business time.</p>
          </div>
          <div className="reports-filter-actions">
            <button type="button" onClick={() => setPreset("today")}>Today</button>
            <button type="button" onClick={() => setPreset("7d")}>7 days</button>
            <button type="button" onClick={() => setPreset("30d")}>30 days</button>
            <button type="button" onClick={() => setPreset("month")}>This month</button>
          </div>
        </div>
        <div className="reports-date-row">
          <label>From<input type="date" value={fromDate} max={toDate || today} onChange={(event) => setFromDate(event.target.value)} /></label>
          <label>To<input type="date" value={toDate} min={fromDate} max={today} onChange={(event) => setToDate(event.target.value)} /></label>
          <button type="button" className="primary" onClick={() => { setError(""); setRefreshNonce((value) => value + 1); }} disabled={loading || !fromDate || !toDate || fromDate > toDate}>
            <RefreshCw size={15} /> {loading ? "Updating…" : "Refresh report"}
          </button>
          <button type="button" onClick={exportCsv} disabled={!report || loading}><Download size={15} /> Export CSV</button>
        </div>
        {fromDate > toDate && <p className="reports-error">The start date must be before the end date.</p>}
        {error && <p className="reports-error" role="alert">{error}</p>}
      </section>

      {loading && !report ? <div className="reports-loading">Loading business report…</div> : null}
      {report && (
        <>
          <div className="stats-grid reports-metrics">
            {metrics.map(([label, value, description]) => (
              <article className="stat-card" key={label}>
                <div className="stat-head">{label}</div>
                <strong>{value}</strong>
                <small>{description}</small>
              </article>
            ))}
          </div>
          <div className="reports-detail-grid">
            <section className="panel reports-chart-panel">
              <div className="panel-head"><div><h2>Daily sales</h2><p>Completed sales by business date</p></div></div>
              {report.daily_sales.length ? (
                <div className="reports-bars">
                  {report.daily_sales.map((day) => (
                    <div className="reports-bar-row" key={day.date}>
                      <span>{new Date(day.date + "T00:00:00").toLocaleDateString(undefined, { day: "numeric", month: "short" })}</span>
                      <div className="reports-bar-track"><i style={{ width: `${Math.max(2, Number(day.sales) / maxDailySales * 100)}%` }} /></div>
                      <b>{money(Number(day.sales),currency)}</b>
                    </div>
                  ))}
                </div>
              ) : <div className="empty-state">No completed sales in this period.</div>}
            </section>
            <section className="panel reports-products-panel">
              <div className="panel-head"><div><h2>Top products</h2><p>Ranked by quantity sold</p></div></div>
              {report.top_products.length ? (
                <div className="table-scroll"><table><thead><tr><th>PRODUCT</th><th>QTY SOLD</th><th>GROSS ITEM SALES</th></tr></thead>
                  <tbody>{report.top_products.map((product) => <tr key={product.product_id}><td>{product.product_name}</td><td>{product.quantity_sold}</td><td>{money(Number(product.revenue),currency)}</td></tr>)}</tbody>
                </table></div>
              ) : <div className="empty-state">No product sales in this period.</div>}
            </section>
          </div>
          <p className="reports-footnote">Voided sales are excluded from sales and profit. Gross payment receipts and refunds are reported by their receipt dates; net cash received subtracts refunds from receipts in the selected period. Net profit is an estimate based on completed-sale product costs and expenses.</p>
        </>
      )}
    </div>
  );
}
