/**
 * amountInput — the one place a ledger amount field is allowed to parse text.
 *
 * Why this exists
 * ---------------
 * Every "Nominal" field in Finance used to be
 *
 *     <input type="number" value={it.amount}
 *            onChange={(e) => setItem(i, "amount", Number(e.target.value))} />
 *
 * Two failure modes stacked on each other:
 *   1. `type="number"` reports "" the moment the box holds only a "-" (not a
 *      valid intermediate number for the DOM), so the keystroke survived in
 *      neither the DOM nor React's value.
 *   2. `Number("")` is 0, so the controlled value snapped back to 0 and the
 *      minus was gone.
 *
 * Typing "-500000" therefore landed as "0500000" → 500000. Salaries — where a
 * kasbon/hutang deduction is a negative line item — could not record a
 * deduction at all. The backend was never the problem: `_sal_create` computes
 * `amount = sum(it["amount"] for it in items)` with no sign guard, and
 * `test_salary_amount_computed_with_negative_component` already proves a
 * negative component reduces the total.
 *
 * The fix keeps the raw text while the user types (so "-", "" and "1." are all
 * legal intermediate states) and converts to a number only on submit.
 */

/** Turn whatever is in an amount field into a finite number. */
export const parseAmount = (raw) => {
  if (raw === null || raw === undefined) return 0;
  if (typeof raw === "number") return Number.isFinite(raw) ? raw : 0;

  // id-ID: "Rp 1.500.000" and "1.500.000,50". A blank or a lone "-" is a
  // legal intermediate keystroke and parses to 0, never NaN.
  const cleaned = String(raw)
    .trim()
    .replace(/^rp\.?\s*/i, "")
    .replace(/,/g, ".")            // decimal comma → decimal point
    .replace(/\.(?=\d{3}\b)/g, "") // then drop thousands-grouping dots
    .replace(/\s+/g, "");

  const n = Number(cleaned);
  return Number.isFinite(n) ? n : 0;
};

/**
 * Keep the user's literal text so a lone "-" is not destroyed.
 *
 * Returns the string to store in state. It is deliberately permissive: an
 * empty string or a lone "-" is a legal intermediate value, not an error.
 */
export const amountFieldValue = (raw) => {
  if (raw === null || raw === undefined) return "";
  return String(raw);
};

/**
 * Sum a list of line items; each amount is parsed with parseAmount.
 * Returns 0 for an empty list. Negative components reduce the total, which is
 * the whole point of a deduction row.
 */
export const sumItems = (items) =>
  (Array.isArray(items) ? items : []).reduce((s, it) => s + parseAmount(it && it.amount), 0);

/**
 * Build the `items` payload for the API from form rows.
 * Blank rows (no description and no amount) are dropped, matching the
 * backend's `_ledger_items` normalisation.
 */
export const itemsPayload = (items) =>
  (Array.isArray(items) ? items : [])
    .map((it) => ({
      description: String((it && it.description) || "").trim(),
      amount: parseAmount(it && it.amount),
      ...(it && it.invoice_id ? { invoice_id: it.invoice_id } : {}),
      ...(it && it.invoice_number ? { invoice_number: it.invoice_number } : {}),
    }))
    .filter((it) => it.description || it.amount !== 0);

/**
 * Display helper in Indonesian accounting style: "-Rp 500.000" for a
 * deduction, "Rp 500.000" for a payment. `idr()` renders "Rp -500.000", which
 * is easy to misread as a positive number with a stray dash.
 */
export const formatIDR = (raw) => {
  const n = parseAmount(raw);
  const abs = Math.round(Math.abs(n)).toLocaleString("id-ID", { maximumFractionDigits: 0 });
  return (n < 0 ? "-Rp " : "Rp ") + abs;
};