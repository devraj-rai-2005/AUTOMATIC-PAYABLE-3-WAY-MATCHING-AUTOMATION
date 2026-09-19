"""
AP 3-Way Match — Matching Microservice (Production Hardened)
============================================================
Handles optimal bipartite line-item assignment via SciPy (Hungarian algorithm)
and fuzzy token similarity via RapidFuzz. Reconciles Invoices, POs, and GRNs.
"""

import re
from collections import defaultdict
from typing import List, Optional

import numpy as np
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field
from rapidfuzz import fuzz
from scipy.optimize import linear_sum_assignment

app = FastAPI(title="AP 3-Way Match Engine", version="1.1")

# ---- Production Tolerance Thresholds ----
PRICE_TOLERANCE_PCT = 0.02         # Unit price deviation permitted: <= 2.0%
TOTAL_TOLERANCE_ABS = 5.00         # Absolute total variance permitted: <= $5.00
TOTAL_TOLERANCE_PCT = 0.01         # Relative total variance permitted: <= 1.0%
VENDOR_MATCH_THRESHOLD = 85.0      # Vendor fuzzy threshold: 0 to 100
LINE_SIMILARITY_MIN_THRESHOLD = 45 # Dissimilarity guard to reject forced mismatches


class InvoiceLine(BaseModel):
    line_number: int
    description: Optional[str] = ""
    quantity: float
    unit_price: float
    line_total: float


class POLine(BaseModel):
    po_line_id: str
    description: Optional[str] = ""
    quantity_ordered: float
    unit_price: float


class GRNLine(BaseModel):
    po_line_id: str
    quantity_received: float


class MatchRequest(BaseModel):
    invoice_id: str
    invoice_vendor_name: Optional[str] = ""
    po_vendor_name: Optional[str] = ""
    invoice_subtotal: Optional[float] = None
    invoice_tax: Optional[float] = 0.0
    invoice_freight: Optional[float] = 0.0
    invoice_total: float
    po_lines: List[POLine] = Field(default_factory=list)
    grn_lines: List[GRNLine] = Field(default_factory=list)
    invoice_lines: List[InvoiceLine] = Field(default_factory=list)


def normalize(text: Optional[str]) -> str:
    """Safely normalizes incoming string fields, defending against NoneType."""
    if not text:
        return ""
    text = str(text).lower()
    text = re.sub(r"[^a-z0-9 ]", " ", text)
    return re.sub(r"\s+", " ", text).strip()


@app.post("/match")
def match_invoice(req: MatchRequest):
    discrepancies = []

    # -------------------------------------------------------------------------
    # 1. Vendor Identity Verification
    # -------------------------------------------------------------------------
    norm_inv_vendor = normalize(req.invoice_vendor_name)
    norm_po_vendor = normalize(req.po_vendor_name)
    vendor_score = float(fuzz.token_sort_ratio(norm_inv_vendor, norm_po_vendor))

    if vendor_score < VENDOR_MATCH_THRESHOLD:
        discrepancies.append({
            "type": "vendor_mismatch",
            "invoice_vendor": req.invoice_vendor_name,
            "po_vendor": req.po_vendor_name,
            "similarity": vendor_score,
        })

    if not req.po_lines:
        raise HTTPException(status_code=400, detail="No PO lines supplied — matching impossible.")
    if not req.invoice_lines:
        raise HTTPException(status_code=400, detail="No invoice lines extracted — matching impossible.")

    # -------------------------------------------------------------------------
    # 2. Cumulative Goods Receipt Aggregation (Multi-GRN Consolidation)
    # -------------------------------------------------------------------------
    received_by_po_line = defaultdict(float)
    for grn in req.grn_lines:
        received_by_po_line[grn.po_line_id] += float(grn.quantity_received)

    # -------------------------------------------------------------------------
    # 3. Hungarian Algorithm Line Assignment
    # -------------------------------------------------------------------------
    n_inv = len(req.invoice_lines)
    n_po = len(req.po_lines)

    cost = np.zeros((n_inv, n_po))
    sim_matrix = np.zeros((n_inv, n_po))

    for i, il in enumerate(req.invoice_lines):
        norm_il_desc = normalize(il.description)
        for j, pl in enumerate(req.po_lines):
            norm_pl_desc = normalize(pl.description)
            desc_sim = float(fuzz.token_sort_ratio(norm_il_desc, norm_pl_desc))
            sim_matrix[i, j] = desc_sim

            denom = pl.unit_price if pl.unit_price > 0.0001 else 0.01
            price_diff = abs(il.unit_price - pl.unit_price) / denom

            # Primary weighting on string similarity + secondary price divergence penalty
            cost[i, j] = (100.0 - desc_sim) + (price_diff * 100.0)

    row_ind, col_ind = linear_sum_assignment(cost)

    assigned_inv_indices = set()
    matched_lines = []

    for i, j in zip(row_ind, col_ind):
        il = req.invoice_lines[i]
        pl = req.po_lines[j]
        similarity = sim_matrix[i, j]

        # Guard: Reject forced matches between completely unrelated lines
        if similarity < LINE_SIMILARITY_MIN_THRESHOLD:
            continue

        assigned_inv_indices.add(i)

        line_result = {
            "invoice_line_number": il.line_number,
            "matched_po_line_id": pl.po_line_id,
            "description_similarity": round(similarity, 2),
        }

        # Price verification
        denom = pl.unit_price if pl.unit_price > 0.0001 else 0.01
        price_variance_pct = abs(il.unit_price - pl.unit_price) / denom
        line_result["price_variance_pct"] = round(price_variance_pct * 100.0, 2)

        if price_variance_pct > PRICE_TOLERANCE_PCT:
            discrepancies.append({
                "type": "price_variance",
                "invoice_line": il.line_number,
                "invoice_unit_price": round(il.unit_price, 4),
                "po_unit_price": round(pl.unit_price, 4),
                "variance_pct": round(price_variance_pct * 100.0, 2),
            })

        # 3-Way Quantity Verification (Invoiced <= Cumulatively Received)
        qty_received = received_by_po_line[pl.po_line_id]
        line_result["qty_received"] = qty_received

        if round(il.quantity, 4) > round(qty_received, 4):
            discrepancies.append({
                "type": "qty_exceeds_received",
                "invoice_line": il.line_number,
                "invoiced_qty": round(il.quantity, 4),
                "received_qty": round(qty_received, 4),
            })

        matched_lines.append(line_result)

    # Detect completely unassigned invoice lines (e.g. extra freight/unmatched rows)
    unassigned_inv_lines = set(range(n_inv)) - assigned_inv_indices
    for idx in unassigned_inv_lines:
        il = req.invoice_lines[idx]
        discrepancies.append({
            "type": "unmatched_invoice_line",
            "invoice_line": il.line_number,
            "description": il.description or "",
            "unit_price": round(il.unit_price, 4),
            "line_total": round(il.line_total, 2),
        })

    # -------------------------------------------------------------------------
    # 4. Total Amount Reconciliation (Tax & Freight Aware)
    # -------------------------------------------------------------------------
    po_lines_sum = sum(pl.unit_price * pl.quantity_ordered for pl in req.po_lines)

    # Reconcile pre-tax subtotal if provided; otherwise reconcile full gross total
    if req.invoice_subtotal is not None and req.invoice_subtotal > 0:
        base_comparison_inv = req.invoice_subtotal
        base_comparison_po = po_lines_sum
    else:
        base_comparison_inv = req.invoice_total
        base_comparison_po = po_lines_sum + (req.invoice_tax or 0.0) + (req.invoice_freight or 0.0)

    total_diff = abs(base_comparison_inv - base_comparison_po)
    allowed_variance = max(TOTAL_TOLERANCE_ABS, base_comparison_po * TOTAL_TOLERANCE_PCT)

    if total_diff > allowed_variance:
        discrepancies.append({
            "type": "total_variance",
            "invoice_amount_compared": round(base_comparison_inv, 2),
            "po_amount_compared": round(base_comparison_po, 2),
            "difference": round(total_diff, 2),
            "allowed_tolerance": round(allowed_variance, 2),
        })

    overall_status = "exception" if discrepancies else "auto_approve"

    # Strict contract match for Postgres 'match_results'
    return {
        "invoice_id": req.invoice_id,
        "overall_status": overall_status,
        "vendor_match_score": round(vendor_score, 2),
        "total_variance_amount": round(total_diff, 2),
        "po_computed_total": round(po_lines_sum, 2),
        "matched_lines": matched_lines,
        "discrepancies": discrepancies,
    }


@app.get("/health")
def health():
    return {"status": "ok", "service": "ap_matching_engine"}