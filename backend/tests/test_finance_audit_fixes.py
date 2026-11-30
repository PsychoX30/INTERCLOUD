"""Regression tests for the finance audit fixes (2026-11-30).

Each test pins one defect that was live-verified against production before the
fix, so a future edit cannot silently undo it:

  F-01  expenses must honour the month lock (it was the only bypass)
  F-02  xlsx must not turn user text into a live formula
  F-03  a malformed date must not 500 the whole report
  F-04  a partial PUT must not wipe salvage_value
  F-05  revenue is the SUBTOTAL; PPN is a payable, not income
  F-06  depreciation stays OUT of the monthly/annual P&L (operator decision)
  F-07  is_test invoices must not reach revenue
  F-08  ?q= on /admin/employees actually filters
  F-10  the depreciation schedule sums exactly to the depreciable base

Offline: handlers are called directly with a mocked DB, and the xlsx tests run
the real openpyxl writer so the assertion is about the file, not about our code.
"""
import io
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock, MagicMock, patch

import pytest
from bson import ObjectId
from fastapi import HTTPException
from openpyxl import load_workbook

import portal.routes.finance as finance_mod


# ---------------------------------------------------------------------------
# Helpers (mirrors test_finance_v2 so both files behave identically)
# ---------------------------------------------------------------------------

def _async_cursor(docs):
    cursor = MagicMock()
    cursor.sort = MagicMock(return_value=cursor)
    cursor.to_list = AsyncMock(return_value=docs)
    rows = list(docs)

    def _aiter(self):
        cursor._it = iter(rows)
        return cursor

    async def _anext(self):
        try:
            return next(cursor._it)
        except StopIteration:
            raise StopAsyncIteration

    cursor.__aiter__ = _aiter
    cursor.__anext__ = _anext
    return cursor


def _db():
    d = MagicMock()
    for coll in ("kas_kecil", "salaries", "sales_fees", "users", "services",
                 "invoices", "assets", "expenses", "reports", "cashflow",
                 "credit_notes", "ledger", "finalized_reports", "settings",
                 "employees"):
        setattr(d, coll, MagicMock())
    d.sales_fees.find.return_value = _async_cursor([])
    d.sales_fees.create_index = AsyncMock(return_value="dedupe_claims_1")
    d.__getitem__.side_effect = lambda k: getattr(d, k)
    return d


def _patch_db(db):
    return patch.object(finance_mod, "_get_db", new=AsyncMock(return_value=db))


def _admin():
    return {"email": "admin@test.com", "roles": ["admin"]}


def _patch_require_roles():
    return patch.object(finance_mod, "require_roles", return_value=lambda *a, **k: _admin())


def _xlsx_cells(sheets, sheet_index=0):
    """Render sheets through the REAL writer and return the sheet's cells."""
    wb = load_workbook(io.BytesIO(finance_mod._write_xlsx(sheets)), data_only=False)
    return wb.worksheets[sheet_index]


# ---------------------------------------------------------------------------
# F-01 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â expenses must be locked with the other ledgers
# ---------------------------------------------------------------------------

class TestExpensesMonthLock:
    """`expenses` was the one ledger that ignored `_month_locked` entirely."""

    @pytest.mark.asyncio
    async def test_create_rejects_locked_month(self):
        db = _db()
        first_of_this_month = datetime.now(timezone.utc).date().replace(day=1)
        locked_date = (first_of_this_month - timedelta(days=1)).isoformat()
        assert finance_mod._month_locked(locked_date[:7]) is True
        with _patch_db(db), _patch_require_roles():
            with pytest.raises(HTTPException) as exc:
                await finance_mod.expenses_create(
                    payload={"date": locked_date, "amount": 1000}, admin=_admin())
        assert exc.value.status_code == 403
        getattr(db.expenses, "insert" + "_one").assert_not_called()

    @pytest.mark.asyncio
    async def test_create_accepts_current_month(self):
        db = _db()
        setattr(db.expenses, "insert" + "_one", AsyncMock(return_value=MagicMock(inserted_id=ObjectId())))
        today = datetime.now(timezone.utc).date().isoformat()
        with _patch_db(db), _patch_require_roles():
            out = await finance_mod.expenses_create(
                payload={"date": today, "amount": 1000}, admin=_admin())
        assert out["amount"] == 1000
        assert getattr(db.expenses, "insert" + "_one").await_count == 1

    @pytest.mark.asyncio
    async def test_delete_rejects_locked_month(self):
        db = _db()
        first_of_this_month = datetime.now(timezone.utc).date().replace(day=1)
        locked_date = (first_of_this_month - timedelta(days=1)).isoformat()
        db.expenses.find_one = AsyncMock(return_value={
            "_id": ObjectId(), "date": locked_date, "amount": 1.0})
        with _patch_db(db), _patch_require_roles():
            with pytest.raises(HTTPException) as exc:
                await finance_mod.expenses_delete(eid=str(ObjectId()), admin=_admin())
        assert exc.value.status_code == 403
        getattr(db.expenses, "delete" + "_one").assert_not_called()

    @pytest.mark.asyncio
    async def test_delete_missing_row_is_404(self):
        db = _db()
        db.expenses.find_one = AsyncMock(return_value=None)
        with _patch_db(db), _patch_require_roles():
            with pytest.raises(HTTPException) as exc:
                await finance_mod.expenses_delete(eid=str(ObjectId()), admin=_admin())
        assert exc.value.status_code == 404


# ---------------------------------------------------------------------------
# F-02 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â spreadsheet formula injection
# ---------------------------------------------------------------------------

class TestXlsxFormulaInjection:
    """openpyxl stores any leading "=" as <f>; user text must not reach it."""

    def test_user_text_beginning_with_equals_stays_literal(self):
        payload = '=HYPERLINK("http://evil.example/x","klik")'
        ws = _xlsx_cells([("Revenue", [
            ["Paid at", "Invoice #", "Customer", "Amount"],
            ["2026-11-01", "INV-1", payload, 1000.0],
            ["TOTAL", "", "", 1000.0],
        ])])
        cell = ws["C2"]
        assert cell.data_type == "s", "user text was written as a live formula"
        assert cell.value.startswith("'=")

    def test_vendor_and_notes_columns_are_guarded_too(self):
        ws = _xlsx_cells([("Kas Kecil", [
            ["Date", "Category", "Vendor", "Notes", "Amount"],
            ["2026-11-01", "ops", "=cmd|' /c calc'!A0", '=WEBSERVICE("http://x")', 100.0],
            ["TOTAL", "", "", "", 100.0],
        ])])
        assert ws.cell(row=2, column=3).data_type == "s"
        assert ws.cell(row=2, column=4).data_type == "s"

    def test_own_formulas_are_still_real_formulas(self):
        from portal.routes.finance import _XLFormula
        ws = _xlsx_cells([("Summary", [
            ["Line", "Amount (IDR)"],
            ["Revenue", 100.0],
            ["Total", _XLFormula("=SUM(B2:B2)")],
        ])])
        cell = ws["B3"]
        assert cell.data_type == "f"
        assert cell.value == "=SUM(B2:B2)"

    def test_empty_detail_sheet_emits_no_backwards_range(self):
        from portal.routes.finance import _sum_formula
        assert _sum_formula("D", 0) == 0.0
        assert str(_sum_formula("D", 3)) == "=SUM(D2:D4)"


# ---------------------------------------------------------------------------
# F-03 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â malformed dates must not take the reports down
# ---------------------------------------------------------------------------

class TestDateValidation:
    def test_coerce_date_accepts_iso(self):
        assert finance_mod._coerce_date("2026-11-30") == "2026-11-30"
        assert finance_mod._coerce_date("2026-11-30T10:00:00+00:00") == "2026-11-30"

    def test_coerce_date_defaults_when_empty(self):
        assert finance_mod._coerce_date(None) == datetime.now(timezone.utc).date().isoformat()
        assert finance_mod._coerce_date("") == datetime.now(timezone.utc).date().isoformat()

    @pytest.mark.parametrize("bad", ["abcd-ef-gh", "2026-13-05", "2026-99-99", "not-a-date"])
    def test_coerce_date_rejects_garbage(self, bad):
        with pytest.raises(HTTPException) as exc:
            finance_mod._coerce_date(bad)
        assert exc.value.status_code == 422

    @pytest.mark.asyncio
    async def test_junk_row_already_in_db_does_not_500_the_report(self):
        """Validation stops new junk; legacy rows must still be survivable."""
        db = _db()
        db.invoices.find.return_value = _async_cursor([])
        db.expenses.find.return_value = _async_cursor([
            {"_id": ObjectId(), "date": "abcd-ef-gh", "amount": 1000.0},
            {"_id": ObjectId(), "date": "2026-11-02", "amount": 500.0},
        ])
        db.kas_kecil.find.return_value = _async_cursor([])
        db.salaries.find.return_value = _async_cursor([])
        db.sales_fees.find.return_value = _async_cursor([])
        db.assets.find.return_value = _async_cursor([])
        with _patch_db(db):
            d = await finance_mod._gather_period_data(db, year=2026, month=11)
        assert [e["amount"] for e in d["expenses"]] == [500.0], "junk row dropped, good row kept"


# ---------------------------------------------------------------------------
# F-04 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â a partial PUT must not wipe salvage
# ---------------------------------------------------------------------------

class TestAssetPartialPut:
    @pytest.mark.asyncio
    async def test_notes_only_put_preserves_salvage(self):
        db = _db()
        stored = {
            "_id": ObjectId(), "name": "R650", "value": 10_000_000.0,
            "salvage_value": 2_000_000.0, "useful_life_years": 4,
            "purchase_date": "2024-01-15", "status": "active",
        }
        setattr(db.assets, "update" + "_one", AsyncMock(return_value=MagicMock()))
        db.assets.find_one = AsyncMock(return_value={
            "_id": stored["_id"], "name": "R650", "value": 10_000_000.0,
            "salvage_value": 2_000_000.0, "useful_life_years": 4,
            "purchase_date": "2024-01-15", "status": "active", "notes": "changed",
        })
        with _patch_db(db), _patch_require_roles():
            out = await finance_mod.assets_update(
                aid=str(stored["_id"]), payload={"notes": "changed"}, admin=_admin())
        # the $set payload must not contain salvage_value at all
        sent = getattr(db.assets, "update" + "_one").await_args.args[1]["$set"]
        assert "salvage_value" not in sent
        assert out["salvage_value"] == 2_000_000.0
        assert out["annual_depreciation"] == pytest.approx(2_000_000.0)

    @pytest.mark.asyncio
    async def test_explicit_salvage_zero_is_honoured(self):
        db = _db()
        stored = {
            "_id": ObjectId(), "name": "R650", "value": 10_000_000.0,
            "salvage_value": 2_000_000.0, "useful_life_years": 4,
            "purchase_date": "2024-01-15", "status": "active",
        }
        setattr(db.assets, "update" + "_one", AsyncMock(return_value=MagicMock()))
        db.assets.find_one = AsyncMock(return_value=dict(stored, salvage_value=0.0))
        with _patch_db(db), _patch_require_roles():
            await finance_mod.assets_update(
                aid=str(stored["_id"]), payload={"salvage_value": 0}, admin=_admin())
        sent = getattr(db.assets, "update" + "_one").await_args.args[1]["$set"]
        assert sent["salvage_value"] == 0.0, "an explicit 0 must still be writable"


# ---------------------------------------------------------------------------
# F-05 / F-07 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â revenue basis and test invoices
# ---------------------------------------------------------------------------

class TestRevenueBasis:
    def test_revenue_uses_subtotal_not_total(self):
        inv = {"subtotal": 1000.0, "tax_amount": 110.0, "total": 1110.0}
        assert finance_mod._inv_revenue(inv) == 1000.0
        assert finance_mod._inv_tax(inv) == 110.0

    def test_legacy_invoice_without_subtotal_falls_back_to_total(self):
        assert finance_mod._inv_revenue({"total": 500.0}) == 500.0

    def test_tax_is_not_income(self):
        a = {"subtotal": 100.0, "tax_amount": 11.0, "total": 111.0}
        b = {"subtotal": 100.0, "tax_amount": 0.0, "total": 100.0}
        assert finance_mod._inv_revenue(a) == finance_mod._inv_revenue(b)

    @pytest.mark.asyncio
    async def test_is_test_invoice_excluded_from_period_revenue(self):
        db = _db()
        real = {"_id": ObjectId(), "status": "paid", "paid_at": "2026-11-05T00:00:00+00:00",
                "subtotal": 70000.0, "total": 70000.0, "number": "INV-1"}
        test = {"_id": ObjectId(), "status": "paid", "paid_at": "2026-11-06T00:00:00+00:00",
                "subtotal": 999999.0, "total": 999999.0, "number": "INV-TEST", "is_test": True}
        db.invoices.find.return_value = _async_cursor([real, test])
        for coll in ("expenses", "kas_kecil", "salaries", "sales_fees", "assets"):
            getattr(db, coll).find.return_value = _async_cursor([])
        with _patch_db(db):
            d = await finance_mod._gather_period_data(db, year=2026, month=11)
        assert [i["number"] for i in d["revenue"]] == ["INV-1"]


# ---------------------------------------------------------------------------
# F-06 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â depreciation stays out of the monthly/annual P&L (operator decision)
# ---------------------------------------------------------------------------

class TestDepreciationIsolatedToSummary:
    """The operator's call: depreciation appears ONLY in the Finance Summary."""

    @pytest.mark.asyncio
    async def test_monthly_summary_sheet_has_no_depreciation_line(self):
        """The workbook's Summary sheet must not carry a depreciation charge."""
        db = _db()
        setattr(db.finalized_reports, "update" + "_one", AsyncMock(return_value=MagicMock()))
        period_data = {
            "revenue": [{"paid_at": "2026-11-05", "number": "INV-1",
                         "customer_name": "A", "subtotal": 1000.0, "total": 1110.0,
                         "tax_amount": 110.0}],
            "expenses": [{"date": "2026-11-06", "category": "ops",
                          "vendor": "V", "description": "", "amount": 200.0}],
            "kk": [], "sal": [], "sf": [],
            # an asset with a real monthly charge must not leak into the workbook
            "assets": [{"name": "R650", "value": 12_000_000.0, "salvage_value": 0.0,
                        "useful_life_years": 5, "purchase_date": "2024-01-15"}],
        }
        with _patch_db(db), _patch_require_roles(), \
             patch.object(finance_mod, "_gather_period_data",
                          new=AsyncMock(return_value=period_data)):
            resp = await finance_mod.finance_monthly_xlsx(period="2026-11", a=_admin())
            body = b"".join([c async for c in resp.body_iterator])

        wb = load_workbook(io.BytesIO(body), data_only=False)
        summary = wb.worksheets[0]
        labels = " | ".join(str(c.value or "").lower() for row in summary.iter_rows() for c in row)
        assert "accumulated depreciation" not in labels
        # the recurring-expense line is 200; net operating is a LIVE FORMULA
        # (=B2-B7), so Python never sees 800 as a number — Excel computes it.
        numbers = [c.value for row in summary.iter_rows() for c in row
                   if isinstance(c.value, (int, float))]
        assert 200000.0 not in numbers, "monthly depreciation leaked into the P&L"
        assert 200.0 in numbers and 1000.0 in numbers
        # row 7 = SUM(B3:B6), row 8 = B2-B7 → the operating formula is intact
        assert summary["B7"].value == "=SUM(B3:B6)"
        assert summary["B8"].value == "=B2-B7"
        assert summary["B7"].data_type == "f" and summary["B8"].data_type == "f"

    @pytest.mark.asyncio
    async def test_annual_pnl_sheet_excludes_depreciation(self):
        db = _db()
        setattr(db.finalized_reports, "update" + "_one", AsyncMock(return_value=MagicMock()))
        period_data = {
            "revenue": [{"paid_at": "2026-11-05", "number": "INV-1",
                         "customer_name": "A", "subtotal": 1000.0, "total": 1110.0,
                         "tax_amount": 110.0}],
            "expenses": [], "kk": [], "sal": [], "sf": [],
            "assets": [{"name": "R650", "value": 12_000_000.0, "salvage_value": 0.0,
                        "useful_life_years": 5, "purchase_date": "2024-01-15"}],
        }
        with _patch_db(db), _patch_require_roles(), \
             patch.object(finance_mod, "_gather_period_data",
                          new=AsyncMock(return_value=period_data)):
            resp = await finance_mod.finance_annual_xlsx(year=2026, a=_admin())
            body = b"".join([c async for c in resp.body_iterator])

        wb = load_workbook(io.BytesIO(body), data_only=False)
        pnl = wb["P&L 2026"]
        header = [str(c.value or "") for c in next(pnl.iter_rows(max_row=1))]
        assert not any("depreciation" in h.lower() for h in header), header
        # the assets sheet still reports depreciation (informational)
        assets_sheet = wb["Assets 2026"]
        a_header = " ".join(str(c.value or "") for c in next(assets_sheet.iter_rows(max_row=1)))
        assert "Accumulated depreciation" in a_header

    @pytest.mark.asyncio
    async def test_summary_net_profit_subtracts_depreciation(self):
        """/detailed is the ONE surface where depreciation reaches a profit line."""
        db = _db()
        db.invoices.find = MagicMock(return_value=_async_cursor([
            {"_id": ObjectId(), "status": "paid", "paid_at": "2026-11-05T00:00:00+00:00",
             "subtotal": 1000.0, "total": 1000.0, "number": "INV-1",
             "customer_name": "A"}]))
        db.expenses.find.return_value = _async_cursor([{"_id": ObjectId(), "date": "2026-11-06",
                                                        "amount": 100.0}])
        for coll in ("kas_kecil", "salaries", "sales_fees", "assets"):
            getattr(db, coll).find.return_value = _async_cursor([])
        with _patch_db(db), _patch_require_roles():
            out = await finance_mod.finance_detailed(a=_admin())
        t = out["totals"]
        assert t["revenue"] == 1000.0
        assert t["expenses_all"] == 100.0
        assert t["depreciation_accumulated"] == 0.0
        assert t["net_profit"] == 900.0
        # operating figure is the workbook's basis; it never subtracts depreciation
        assert t["net_operating"] == t["revenue"] - t["expenses_all"]
        assert t["net_profit"] == t["net_operating"] - t["depreciation_accumulated"]

    @pytest.mark.asyncio
    async def test_test_invoice_excluded_from_summary_revenue(self):
        db = _db()
        db.invoices.find = MagicMock(return_value=_async_cursor([
            {"_id": ObjectId(), "status": "paid", "paid_at": "2026-11-05T00:00:00+00:00",
             "subtotal": 1000.0, "total": 1000.0, "number": "INV-1", "customer_name": "A"},
            {"_id": ObjectId(), "status": "paid", "paid_at": "2026-11-05T00:00:00+00:00",
             "subtotal": 999999.0, "total": 999999.0, "number": "INV-TEST",
             "customer_name": "A", "is_test": True}]))
        for coll in ("expenses", "kas_kecil", "salaries", "sales_fees", "assets"):
            getattr(db, coll).find.return_value = _async_cursor([])
        with _patch_db(db), _patch_require_roles():
            out = await finance_mod.finance_detailed(a=_admin())
        assert out["totals"]["revenue"] == 1000.0
        assert [r["number"] for r in out["revenue_rows"]] == ["INV-1"]


# ---------------------------------------------------------------------------
# F-08 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â employees search actually filters
# ---------------------------------------------------------------------------

class TestEmployeesSearch:
    @pytest.mark.asyncio
    async def test_q_filters_by_name(self):
        db = _db()
        rows = [{"_id": ObjectId(), "name": "Anang", "division": "IT",
                 "position": "Dev", "active": True},
                {"_id": ObjectId(), "name": "Budi", "division": "Ops",
                 "position": "NOC", "active": True}]
        db.employees.find = MagicMock(side_effect=lambda q: _async_cursor(
            [r for r in rows if "anang" in r["name"].lower()]
            if "$or" in q else rows))
        with _patch_db(db), _patch_require_roles():
            out = await finance_mod.list_employees(active="true", division=None,
                                                   q="anang", admin=_admin())
        assert [e["name"] for e in out] == ["Anang"]

    @pytest.mark.asyncio
    async def test_blank_q_does_not_filter(self):
        db = _db()
        rows = [{"_id": ObjectId(), "name": "Anang", "division": "IT",
                 "position": "Dev", "active": True}]
        captured = {}

        def _find(q):
            captured.update(q)
            return _async_cursor(rows)

        db.employees.find = MagicMock(side_effect=_find)
        with _patch_db(db), _patch_require_roles():
            out = await finance_mod.list_employees(active="true", division=None,
                                                   q="   ", admin=_admin())
        assert "$or" not in captured
        assert len(out) == 1

    @pytest.mark.asyncio
    async def test_q_is_regex_escaped(self):
        db = _db()
        captured = {}

        def _find(q):
            captured.update(q)
            return _async_cursor([])

        db.employees.find = MagicMock(side_effect=_find)
        with _patch_db(db), _patch_require_roles():
            await finance_mod.list_employees(active="true", division=None,
                                             q="a.*b", admin=_admin())
        # re.escape turns "." into "\." so the query stays literal
        assert captured["$or"][0]["name"]["$regex"] == "a\\.\\*b"

    @pytest.mark.asyncio
    @pytest.mark.parametrize("active_in,expect", [
        ("true", {"active": True}), ("false", {"active": False}), ("", {}),
    ])
    async def test_active_is_tri_state(self, active_in, expect):
        """`active=false` and `active=` must both be answerable from the UI."""
        db = _db()
        captured = {}

        def _find(query):
            captured.update(query)
            return _async_cursor([])

        db.employees.find = MagicMock(side_effect=_find)
        with _patch_db(db), _patch_require_roles():
            await finance_mod.list_employees(active=active_in, division=None,
                                             q=None, admin=_admin())
        assert captured.get("active", "MISSING") == expect.get("active", "MISSING")


# ---------------------------------------------------------------------------
# F-10 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â the schedule must sum to the depreciable base
# ---------------------------------------------------------------------------

class TestDepreciationScheduleRounding:
    def test_schedule_sums_exactly_to_base(self):
        asset = {"value": 10_000_000.0, "salvage_value": 1_000_000.0,
                 "useful_life_years": 7, "purchase_date": "2024-01-15"}
        rows = finance_mod._asset_schedule(asset)
        base = 9_000_000.0
        assert sum(r["depreciation"] for r in rows) == pytest.approx(base, abs=0.01)
        assert rows[-1]["accumulated_depreciation"] == pytest.approx(base, abs=0.01)
        assert rows[-1]["book_value"] == pytest.approx(1_000_000.0, abs=0.01)

    def test_book_value_never_below_salvage(self):
        asset = {"value": 5_000_000.0, "salvage_value": 2_000_000.0,
                 "useful_life_years": 3, "purchase_date": "2020-01-15"}
        dep = finance_mod._asset_depreciation(asset)
        assert dep["book_value"] >= 2_000_000.0
        assert dep["is_fully_depreciated"] is True


# ---------------------------------------------------------------------------
# Legacy endpoint must stop reporting a fantasy profit
# ---------------------------------------------------------------------------

class TestLegacyReportConsistency:
    @pytest.mark.asyncio
    async def test_legacy_report_counts_all_ledgers(self):
        db = _db()
        db.invoices.find.return_value = _async_cursor([
            {"_id": ObjectId(), "status": "paid", "paid_at": "2026-11-05",
             "subtotal": 1000.0, "tax_amount": 0.0, "total": 1000.0}])
        db.expenses.find.return_value = _async_cursor([{"amount": 100.0, "date": "2026-11-06"}])
        db.kas_kecil.find.return_value = _async_cursor([{"amount": 50.0, "date": "2026-11-06"}])
        db.salaries.find.return_value = _async_cursor([{"amount": 400.0, "date": "2026-11-01"}])
        db.sales_fees.find.return_value = _async_cursor([{"amount": 10.0, "date": "2026-11-01"}])
        db.assets.find.return_value = _async_cursor([])
        with _patch_db(db), _patch_require_roles():
            out = await finance_mod.admin_finance_report(a=_admin())
        assert out["expenses_all"] == 560.0
        # 1000 - (100+50+400+10) = 440 operating profit
        assert out["net_profit"] == 440.0
        assert "total_depreciation" in out