-- ============================================================================
-- AI Accounts Payable 3-Way Match — PostgreSQL Schema (V1 Production Fixed)
-- Target: PostgreSQL 14+
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS ap_automation;
SET search_path TO ap_automation, public;

CREATE EXTENSION IF NOT EXISTS "pgcrypto";   -- gen_random_uuid()
CREATE EXTENSION IF NOT EXISTS "pg_trgm";     -- fuzzy vendor-name search / indexing

-- ----------------------------------------------------------------------------
-- Vendors (synced nightly + on-demand from ERP)
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.vendors (
    vendor_id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    erp_vendor_id     TEXT NOT NULL UNIQUE,          -- NetSuite internalId
    legal_name        TEXT NOT NULL,
    normalized_name   TEXT NOT NULL,                 -- lowercase, punctuation stripped
    tax_id            TEXT,
    default_currency  TEXT NOT NULL DEFAULT 'USD',
    active            BOOLEAN NOT NULL DEFAULT TRUE,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_vendors_trgm ON ap_automation.vendors USING gin (normalized_name gin_trgm_ops);

-- ----------------------------------------------------------------------------
-- Purchase Orders + lines (synced from ERP)
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.purchase_orders (
    po_id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    erp_po_id         TEXT NOT NULL UNIQUE,              -- NetSuite internalId
    po_number         TEXT NOT NULL UNIQUE,              -- human-readable tranId
    vendor_id         UUID NOT NULL REFERENCES ap_automation.vendors(vendor_id) ON DELETE RESTRICT,
    status            TEXT NOT NULL CHECK (status IN ('open','partially_received','closed','cancelled')),
    currency          TEXT NOT NULL DEFAULT 'USD',
    subtotal_amount   NUMERIC(14,2) NOT NULL DEFAULT 0.00,
    tax_amount        NUMERIC(14,2) NOT NULL DEFAULT 0.00,
    freight_amount    NUMERIC(14,2) NOT NULL DEFAULT 0.00,
    total_amount      NUMERIC(14,2) NOT NULL,
    created_date      DATE,
    last_modified_erp TIMESTAMPTZ,                      -- for incremental sync watermark
    synced_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_po_number ON ap_automation.purchase_orders(po_number);
CREATE INDEX IF NOT EXISTS idx_po_vendor ON ap_automation.purchase_orders(vendor_id);

CREATE TABLE ap_automation.po_lines (
    po_line_id        UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    po_id             UUID NOT NULL REFERENCES ap_automation.purchase_orders(po_id) ON DELETE CASCADE,
    erp_line_id       TEXT NOT NULL,
    line_number       INT NOT NULL,
    sku               TEXT,
    description       TEXT NOT NULL DEFAULT '',
    quantity_ordered  NUMERIC(14,4) NOT NULL,
    unit_price        NUMERIC(14,4) NOT NULL,
    line_total        NUMERIC(14,2) NOT NULL,
    UNIQUE (po_id, erp_line_id)
);
CREATE INDEX IF NOT EXISTS idx_po_lines_poid ON ap_automation.po_lines(po_id);

-- ----------------------------------------------------------------------------
-- Goods Receipts + lines (synced from ERP / WMS)
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.goods_receipts (
    grn_id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    erp_grn_id      TEXT NOT NULL UNIQUE,
    po_id           UUID NOT NULL REFERENCES ap_automation.purchase_orders(po_id) ON DELETE CASCADE,
    received_date   DATE NOT NULL,
    synced_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_goods_receipts_po ON ap_automation.goods_receipts(po_id);

CREATE TABLE ap_automation.grn_lines (
    grn_line_id        UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    grn_id             UUID NOT NULL REFERENCES ap_automation.goods_receipts(grn_id) ON DELETE CASCADE,
    po_line_id         UUID NOT NULL REFERENCES ap_automation.po_lines(po_line_id) ON DELETE CASCADE,
    quantity_received  NUMERIC(14,4) NOT NULL,
    UNIQUE (grn_id, po_line_id)
);
CREATE INDEX IF NOT EXISTS idx_grn_lines_poline ON ap_automation.grn_lines(po_line_id);

-- Cumulative received per PO line (across multiple shipments/receipts)
CREATE OR REPLACE VIEW ap_automation.v_po_line_received_totals AS
SELECT 
    po_line_id, 
    COALESCE(SUM(quantity_received), 0.0000) AS total_received
FROM ap_automation.grn_lines
GROUP BY po_line_id;

-- ----------------------------------------------------------------------------
-- Invoices ingested from email -> OCR -> LLM pipeline
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.invoices (
    invoice_id        UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    vendor_id         UUID REFERENCES ap_automation.vendors(vendor_id) ON DELETE SET NULL,
    vendor_name_raw   TEXT NOT NULL,
    invoice_number    TEXT NOT NULL,
    po_number_raw     TEXT,
    po_id             UUID REFERENCES ap_automation.purchase_orders(po_id) ON DELETE SET NULL,
    invoice_date      DATE,
    due_date          DATE,
    currency          TEXT NOT NULL DEFAULT 'USD',
    subtotal_amount   NUMERIC(14,2),
    tax_amount        NUMERIC(14,2) DEFAULT 0.00,
    freight_amount    NUMERIC(14,2) DEFAULT 0.00,
    total_amount      NUMERIC(14,2) NOT NULL,
    source_email_id   TEXT,
    s3_object_key     TEXT NOT NULL,
    ocr_confidence    NUMERIC(5,2),
    extraction_method TEXT NOT NULL DEFAULT 'textract+claude',
    status            TEXT NOT NULL DEFAULT 'received' CHECK (status IN (
                          'received','extracted','extraction_failed','duplicate',
                          'no_po_match','matched_auto','matched_exception',
                          'pending_approval','approved','rejected',
                          'posted_to_erp','post_failed'
                      )),
    n8n_execution_id  TEXT,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Idempotency Guard (PostgreSQL 14 & 15+ compatible with COALESCE sentinel)
CREATE UNIQUE INDEX IF NOT EXISTS idx_invoices_idempotency_guard 
ON ap_automation.invoices (
    COALESCE(vendor_id, '00000000-0000-0000-0000-000000000000'::uuid), 
    invoice_number
);

CREATE INDEX IF NOT EXISTS idx_invoices_status ON ap_automation.invoices(status);
CREATE INDEX IF NOT EXISTS idx_invoices_po ON ap_automation.invoices(po_id);

CREATE TABLE ap_automation.invoice_lines (
    invoice_line_id     UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id          UUID NOT NULL REFERENCES ap_automation.invoices(invoice_id) ON DELETE CASCADE,
    line_number         INT NOT NULL,
    description_raw     TEXT NOT NULL DEFAULT '',
    quantity            NUMERIC(14,4) NOT NULL,
    unit_price          NUMERIC(14,4) NOT NULL,
    line_total          NUMERIC(14,2) NOT NULL,
    matched_po_line_id  UUID REFERENCES ap_automation.po_lines(po_line_id) ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS idx_inv_lines_invid ON ap_automation.invoice_lines(invoice_id);

-- ----------------------------------------------------------------------------
-- Match results (output of the Python matching engine)
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.match_results (
    match_id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id              UUID NOT NULL REFERENCES ap_automation.invoices(invoice_id) ON DELETE CASCADE,
    po_id                   UUID REFERENCES ap_automation.purchase_orders(po_id) ON DELETE SET NULL,
    overall_status          TEXT NOT NULL CHECK (overall_status IN ('auto_approve','exception')),
    vendor_match_score      NUMERIC(5,2) NOT NULL,
    total_variance_amount   NUMERIC(14,2) NOT NULL DEFAULT 0.00,
    discrepancies           JSONB NOT NULL DEFAULT '[]',
    matched_at              TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_match_results_inv ON ap_automation.match_results(invoice_id);

-- ----------------------------------------------------------------------------
-- Human approvals (Slack interactive Block Kit round-trip)
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.approvals (
    approval_id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id          UUID NOT NULL REFERENCES ap_automation.invoices(invoice_id) ON DELETE CASCADE,
    requested_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    slack_message_ts    TEXT,
    resume_webhook_url  TEXT,
    approver_slack_id   TEXT,
    decision            TEXT CHECK (decision IN ('approved','rejected')),
    decision_reason     TEXT,
    decided_at          TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS idx_approvals_inv ON ap_automation.approvals(invoice_id);

-- ----------------------------------------------------------------------------
-- Audit log (append-only)
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.audit_log (
    audit_id            BIGSERIAL PRIMARY KEY,
    invoice_id          UUID REFERENCES ap_automation.invoices(invoice_id) ON DELETE CASCADE,
    n8n_execution_id    TEXT,
    node_name           TEXT,
    event               TEXT NOT NULL,
    payload             JSONB,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_audit_invoice ON ap_automation.audit_log(invoice_id);

-- ----------------------------------------------------------------------------
-- Error log (populated by AP_Error_Handler workflow)
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.error_log (
    error_id            BIGSERIAL PRIMARY KEY,
    n8n_execution_id    TEXT,
    workflow_name       TEXT,
    node_name           TEXT,
    error_message       TEXT,
    error_stack         TEXT,
    invoice_id          UUID REFERENCES ap_automation.invoices(invoice_id) ON DELETE SET NULL,
    occurred_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    resolved            BOOLEAN NOT NULL DEFAULT FALSE
);

-- ----------------------------------------------------------------------------
-- Sync watermarks (incremental ERP pulls)
-- ----------------------------------------------------------------------------
CREATE TABLE ap_automation.sync_state (
    sync_key         TEXT PRIMARY KEY,
    last_synced_at   TIMESTAMPTZ NOT NULL
);

INSERT INTO ap_automation.sync_state (sync_key, last_synced_at) VALUES
    ('netsuite_po', now() - interval '30 days'),
    ('netsuite_grn', now() - interval '30 days')
ON CONFLICT (sync_key) DO NOTHING;