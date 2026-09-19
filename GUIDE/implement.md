
# Autonomous Accounts Payable (AP) 3-Way Matching Engine

An enterprise-ready, fully automated Accounts Payable system orchestrating **n8n**, **Supabase (PostgreSQL)**, **Google Workspace (Gmail & Drive)**, **Google Gemini (Vision LLM)**, and **Slack**.

The system ingests unstructured vendor invoice PDFs directly from email, extracts structured line-item data via Gemini Vision, validates invoice details against internal Purchase Orders (POs) and Goods Received Notes (GRNs) using deterministic matching rules, handles automated approval or human-in-the-loop escalation, and maintains an immutable audit trail with zero manual data entry.

---

## 1. Architectural Blueprint

```text
                  +-----------------------------+
                  | Gmail Trigger (PDF Invoice) |
                  +--------------+--------------+
                                 |
                     [Google Drive Archival]
                                 |
                      [Gemini 1.5/Flash OCR]
                                 |
                   [JSON Schema & Math Validation]
                                 |
           +---------------------+---------------------+
           |                                           |
    [Valid Schema]                            [Invalid Extraction]
           |                                           |
[Insert Invoice Idempotent]                     [Slack Alert: Bad OCR]
           |
    [Is Duplicate?]
     /           \
   Yes             No
   |                |
   v                v
[Slack Notice]    [Insert Line Items]
                       |
                       v
             [Fetch PO & GRN from DB]
                       |
                       v
             [Deterministic 3-Way Match]
                       |
        +--------------+----------------+
        |              |                |
        | Unit Price   | Qty            | Total
        | Variance     | Variance       | Variance
        | <= 2%        | <= GRN Qty     | <= $5 or 1%
        +--------------+----------------+
                       |
                       v
          [Insert ap_automation.match_results]
                       |
                       v
             [Route by Status: Switch Node]
                    /              \
                   /                \
                  v                  v
          [auto_approve]        [exception]
                |                    |
                v                    v
        [Update Status]    [Interactive Slack Block Kit]
       ('posted_to_erp')          /              \
             |               (Approve)          (Reject)
             v                   |                  |
      [Slack Success]            v                  v
                           [Override Log]    [Update Rejected]
```

### The 3 Core Workflows

1. **`1_AP 3-Way Match — Main`**: Event-driven ingestion, document archiving, Gemini multi-modal extraction, schema validation, idempotent database storage, mathematical 3-way matching, ERP posting, and exception routing.
2. **`2_AP_Error_Handler`**: Centralized Dead-Letter Queue (DLQ) listening on `Error Trigger`. Catches any node crash across workflows, logs detailed stack traces into Supabase, and issues actionable Slack alerts with direct execution inspection links.
3. **`3_AP_PO_GRN_Sync`**: Scheduled 15-minute watermark reconciler that ingests updated POs and warehouse Goods Receipts directly into Supabase to maintain synchronization across all ERP entities.

---

## 2. Technology Stack & Prerequisites

- **Workflow Orchestration**: n8n (v1.40.0+ / Self-hosted Docker)
- **Database & Source of Truth**: Supabase / PostgreSQL 15+
- **LLM Engine**: Google Gemini API (`gemini-1.5-flash` or `gemini-pro-vision`)
- **Document Ingestion & Storage**: Gmail API & Google Drive API
- **Notifications & HITL Approvals**: Slack Web API (Interactive Block Kit & Webhooks)
- **Reverse Proxy / Ingress**: Caddy, Nginx, or ngrok (HTTPS required for Slack interactive buttons)

---

## 3. Database Schema (`ap_automation`)

Deploy this schema into the Supabase SQL editor:

```sql
CREATE SCHEMA IF NOT EXISTS ap_automation;

-- 1. Vendors
CREATE TABLE ap_automation.vendors (
    vendor_id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    erp_vendor_id      TEXT UNIQUE NOT NULL,
    legal_name         TEXT NOT NULL,
    normalized_name    TEXT NOT NULL,
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 2. Purchase Orders
CREATE TABLE ap_automation.purchase_orders (
    po_id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    erp_po_id          TEXT UNIQUE NOT NULL,
    po_number          TEXT UNIQUE NOT NULL,
    vendor_id          UUID REFERENCES ap_automation.vendors(vendor_id) ON DELETE RESTRICT,
    status             TEXT NOT NULL,
    currency           VARCHAR(3) NOT NULL DEFAULT 'USD',
    total_amount       NUMERIC(12,2) NOT NULL,
    last_modified_erp  TIMESTAMPTZ,
    synced_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 3. Purchase Order Lines
CREATE TABLE ap_automation.po_lines (
    po_line_id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    po_id              UUID REFERENCES ap_automation.purchase_orders(po_id) ON DELETE CASCADE,
    line_number        INT NOT NULL,
    description        TEXT NOT NULL,
    quantity_ordered   NUMERIC(10,2) NOT NULL,
    unit_price         NUMERIC(10,2) NOT NULL,
    line_total         NUMERIC(12,2) NOT NULL,
    CONSTRAINT uq_po_line UNIQUE (po_id, line_number)
);

-- 4. Goods Receipts (GRN)
CREATE TABLE ap_automation.goods_receipts (
    grn_id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    erp_grn_id         TEXT UNIQUE NOT NULL,
    po_id              UUID REFERENCES ap_automation.purchase_orders(po_id) ON DELETE CASCADE,
    received_date      DATE NOT NULL,
    synced_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 5. Goods Receipt Lines
CREATE TABLE ap_automation.grn_lines (
    grn_line_id        UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    grn_id             UUID REFERENCES ap_automation.goods_receipts(grn_id) ON DELETE CASCADE,
    po_line_id         UUID REFERENCES ap_automation.po_lines(po_line_id) ON DELETE RESTRICT,
    quantity_received  NUMERIC(10,2) NOT NULL
);

-- 6. Helper View: Total Receipts per PO Line
CREATE OR REPLACE VIEW ap_automation.v_po_line_received_totals AS
SELECT
    po_line_id,
    COALESCE(SUM(quantity_received), 0) AS total_received
FROM ap_automation.grn_lines
GROUP BY po_line_id;

-- 7. Invoices (Idempotent by vendor_id + invoice_number)
CREATE TABLE ap_automation.invoices (
    invoice_id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_number     TEXT NOT NULL,
    vendor_id          UUID REFERENCES ap_automation.vendors(vendor_id) ON DELETE RESTRICT,
    po_number          TEXT NOT NULL,
    subtotal           NUMERIC(12,2) NOT NULL,
    tax_amount         NUMERIC(12,2) DEFAULT 0.00,
    total_amount       NUMERIC(12,2) NOT NULL,
    currency           VARCHAR(3) NOT NULL DEFAULT 'USD',
    drive_file_id      TEXT,
    status             TEXT NOT NULL DEFAULT 'pending_match',
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_vendor_invoice UNIQUE (vendor_id, invoice_number)
);

-- 8. Invoice Lines
CREATE TABLE ap_automation.invoice_lines (
    invoice_line_id    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id         UUID REFERENCES ap_automation.invoices(invoice_id) ON DELETE CASCADE,
    line_number        INT NOT NULL,
    description        TEXT NOT NULL,
    quantity           NUMERIC(10,2) NOT NULL,
    unit_price         NUMERIC(10,2) NOT NULL,
    line_total         NUMERIC(12,2) NOT NULL,
    CONSTRAINT uq_inv_line UNIQUE (invoice_id, line_number)
);

-- 9. Match Results Audit Trail
CREATE TABLE ap_automation.match_results (
    match_id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id             UUID REFERENCES ap_automation.invoices(invoice_id) ON DELETE CASCADE,
    po_id                  UUID REFERENCES ap_automation.purchase_orders(po_id) ON DELETE SET NULL,
    overall_status         TEXT NOT NULL,
    vendor_match_score     NUMERIC(5,2),
    total_variance_amount  NUMERIC(12,2),
    discrepancies          JSONB DEFAULT '[]'::jsonb,
    matched_at             TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 10. Manual Approval Overrides
CREATE TABLE ap_automation.approvals (
    approval_id        UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id         UUID REFERENCES ap_automation.invoices(invoice_id) ON DELETE CASCADE,
    action             TEXT NOT NULL,
    approver_user_id   TEXT NOT NULL,
    occurred_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 11. Sync Watermarks
CREATE TABLE ap_automation.sync_state (
    sync_key           TEXT PRIMARY KEY,
    last_synced_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO ap_automation.sync_state (sync_key, last_synced_at)
VALUES
    ('netsuite_po', now() - INTERVAL '30 days'),
    ('netsuite_grn', now() - INTERVAL '30 days')
ON CONFLICT (sync_key) DO NOTHING;

-- 12. Centralized Error Log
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

-- Performance Indexes
CREATE INDEX IF NOT EXISTS idx_po_number ON ap_automation.purchase_orders(po_number);
CREATE INDEX IF NOT EXISTS idx_invoice_po_ref ON ap_automation.invoices(po_number);
CREATE INDEX IF NOT EXISTS idx_invoice_status ON ap_automation.invoices(status);
```

---

## 4. Environment Configuration (`.env`)

```dotenv
# ==========================================
# n8n Orchestrator Core Settings
# ==========================================
N8N_PORT=5678
N8N_PROTOCOL=https
N8N_HOST=your-subdomain.your-domain.com
WEBHOOK_URL=https://your-subdomain.your-domain.com/
GENERIC_TIMEZONE=UTC
N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true
N8N_DEFAULT_BINARY_DATA_MODE=filesystem

# Execution Pruning & Log Maintenance
EXECUTIONS_DATA_PRUNE=true
EXECUTIONS_DATA_MAX_AGE=168
EXECUTIONS_DATA_PRUNE_MAX_COUNT=50000

# Security
N8N_ENCRYPTION_KEY=replace-with-a-random-32-char-string

# ==========================================
# Supabase PostgreSQL Connection
# ==========================================
DB_POSTGRESDB_HOST=aws-0-xx.pooler.supabase.com
DB_POSTGRESDB_PORT=5432
DB_POSTGRESDB_DATABASE=postgres
DB_POSTGRESDB_USER=postgres.your-project-ref
DB_POSTGRESDB_PASSWORD=your-secure-db-password
DB_POSTGRESDB_SCHEMA=ap_automation

# ==========================================
# External Service Credentials
# ==========================================
GEMINI_API_KEY=AIzaSy...
SLACK_BOT_TOKEN=xoxb-...
SLACK_ALERTS_CHANNEL_ID=C0C0XSQP2DV
```

> **Security note:** Never commit real API keys, Slack tokens, database passwords, or encryption keys to source control. Keep `.env` out of Git using `.gitignore`.

---

## 5. Local Setup & Testing Mode

### Step 1: Initialize Local Tunnel

Because Slack interactive buttons and external webhooks require valid HTTPS, expose your local instance via ngrok:

```bash
ngrok http 5678
```

Take note of the resulting public URL, for example:

```text
https://abc-123.ngrok-free.dev
```

### Step 2: Run n8n Container

```bash
docker run -d \
  --name n8n-ap-local \
  -p 5678:5678 \
  --env-file .env \
  -e N8N_HOST="abc-123.ngrok-free.dev" \
  -e WEBHOOK_URL="https://abc-123.ngrok-free.dev/" \
  -v n8n_data:/home/node/.n8n \
  docker.n8n.io/n8nio/n8n:latest
```

### Step 3: Register Credentials in n8n UI

Navigate to:

```text
http://localhost:5678
```

Configure the following credentials:

- **Postgres account**: Select **PostgreSQL**, use your Supabase credentials (SSL required).
- **Slack account**: Select **Slack API**, provide your Slack Bot token (`xoxb-...`).
- **Gmail OAuth2**: Authenticate against your AP monitoring Google account.
- **Google Drive OAuth2**: Authorize access to archive invoice PDFs.
- **Google Gemini API**: Set Header Authentication with header `x-goog-api-key`.

### Step 4: Import and Wire Workflows

1. Import **`2_AP_Error_Handler`** → Set to **Active**.
2. Import **`3_AP_PO_GRN_Sync`**:
   - Open **Workflow Settings** → Set **Error Workflow** to `2_AP_Error_Handler` → Save and set to **Active**.
3. Import **`1_AP 3-Way Match — Main`**:
   - Open **Workflow Settings** → Set **Error Workflow** to `2_AP_Error_Handler` → Save and set to **Active**.

---

## 6. Production Deployment Mode

Production deployments utilize Docker Compose, persistent volumes, connection pooling to prevent database exhaustion, and Caddy for automated TLS termination.

### `docker-compose.yml`

```yaml
version: '3.8'

services:
  n8n:
    image: docker.n8n.io/n8nio/n8n:latest
    restart: always
    ports:
      - "127.0.0.1:5678:5678"
    environment:
      - N8N_HOST=${N8N_HOST}
      - N8N_PORT=5678
      - N8N_PROTOCOL=https
      - WEBHOOK_URL=${WEBHOOK_URL}
      - N8N_ENCRYPTION_KEY=${N8N_ENCRYPTION_KEY}
      - N8N_DEFAULT_BINARY_DATA_MODE=filesystem
      - EXECUTIONS_DATA_PRUNE=true
      - EXECUTIONS_DATA_MAX_AGE=168
      - EXECUTIONS_DATA_PRUNE_MAX_COUNT=50000
      - GENERIC_TIMEZONE=UTC
    volumes:
      - /var/n8n/data:/home/node/.n8n
      - /var/n8n/files:/home/node/files
    logging:
      driver: "json-file"
      options:
        max-size: "20m"
        max-file: "5"

  caddy:
    image: caddy:2-alpine
    restart: always
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile
      - /var/caddy/data:/data
      - /var/caddy/config:/config
    depends_on:
      - n8n
```

### `Caddyfile`

```caddyfile
your-subdomain.your-domain.com {
    reverse_proxy n8n:5678 {
        flush_interval -1
    }
}
```

### Production Checklist

1. **Connection Pooling**: Update n8n PostgreSQL credentials to target Supabase's **Session Pooler (port `5432`)** or **Transaction Pooler (port `6543`)** rather than direct database instances.
2. **Slack Interactivity**: Set your Slack App's **Interactive Components Request URL** to:

   ```text
   https://your-subdomain.your-domain.com/webhook/slack-ap-approval
   ```
3. **Execution Cleanup**: Confirm `EXECUTIONS_DATA_PRUNE=true` is present to maintain container disk integrity.
4. **Active States**: Confirm all 3 workflows are set to **Active**.

---

## 7. Verification & Testing Runbook

### Seed Baseline PO and Receipt Records

Execute the following in Supabase SQL Editor:

```sql
-- 1. Seed Vendor
INSERT INTO ap_automation.vendors (erp_vendor_id, legal_name, normalized_name)
VALUES ('VEND-001', 'ACME Industrial Supplies Inc.', 'acme industrial supplies inc')
ON CONFLICT (erp_vendor_id) DO NOTHING;

-- 2. Seed Purchase Order (PO-10492)
INSERT INTO ap_automation.purchase_orders (erp_po_id, po_number, vendor_id, status, currency, total_amount)
SELECT 'NS-PO-10492', 'PO-10492', vendor_id, 'partially_received', 'USD', 550.80
FROM ap_automation.vendors WHERE erp_vendor_id = 'VEND-001'
ON CONFLICT (erp_po_id) DO NOTHING;

-- 3. Seed PO Lines
INSERT INTO ap_automation.po_lines (po_id, line_number, description, quantity_ordered, unit_price, line_total)
SELECT po_id, 1, 'Heavy Duty Steel Flange 2-inch', 10, 45.00, 450.00
FROM ap_automation.purchase_orders WHERE po_number = 'PO-10492'
ON CONFLICT (po_id, line_number) DO NOTHING;

INSERT INTO ap_automation.po_lines (po_id, line_number, description, quantity_ordered, unit_price, line_total)
SELECT po_id, 2, 'Industrial Rubber Gasket Seal', 5, 12.00, 60.00
FROM ap_automation.purchase_orders WHERE po_number = 'PO-10492'
ON CONFLICT (po_id, line_number) DO NOTHING;

-- 4. Seed Goods Receipt (GRN-9901)
INSERT INTO ap_automation.goods_receipts (erp_grn_id, po_id, received_date)
SELECT 'GRN-9901', po_id, '2026-09-10'
FROM ap_automation.purchase_orders WHERE po_number = 'PO-10492'
ON CONFLICT (erp_grn_id) DO NOTHING;

-- 5. Seed GRN Received Lines
INSERT INTO ap_automation.grn_lines (grn_id, po_line_id, quantity_received)
SELECT
    (SELECT grn_id
     FROM ap_automation.goods_receipts
     WHERE erp_grn_id = 'GRN-9901'),
    po_line_id,
    10
FROM ap_automation.po_lines
WHERE po_id = (
    SELECT po_id
    FROM ap_automation.purchase_orders
    WHERE po_number = 'PO-10492'
)
AND line_number = 1
ON CONFLICT DO NOTHING;

INSERT INTO ap_automation.grn_lines (grn_id, po_line_id, quantity_received)
SELECT
    (SELECT grn_id
     FROM ap_automation.goods_receipts
     WHERE erp_grn_id = 'GRN-9901'),
    po_line_id,
    5
FROM ap_automation.po_lines
WHERE po_id = (
    SELECT po_id
    FROM ap_automation.purchase_orders
    WHERE po_number = 'PO-10492'
)
AND line_number = 2
ON CONFLICT DO NOTHING;
```

### Test Scenarios

| Test Case                                | Method                                                                                         | Expected System Behavior                                                                                                                                               |
| ---------------------------------------- | ---------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **1. Standard Auto-Approve**       | Send email with invoice PDF for`PO-10492`, 10 flanges ($45), 5 gaskets ($12), Total $550.80. | 3-way match resolves with zero discrepancies. Invoice status is marked as`posted_to_erp`. Slack receives green confirmation.                                         |
| **2. Idempotency Trap**            | Send the exact same email invoice a second time.                                               | `Insert Invoice (Idempotent)` detects conflict and returns `is_new_record: false`. Execution routes to `Notify Duplicate Invoice` and halts cleanly.             |
| **3. Price Variance Exception**    | Send invoice for`PO-10492` where flange unit price is `$55.00` (> 2% variance).            | System flags`price_variance` discrepancy. Match status is `exception`. Dispatches interactive Slack Block Kit with **Approve** and **Reject** buttons. |
| **4. Quantity Variance Exception** | Send invoice for`PO-10492` billing for 15 flanges (only 10 received in GRN).                 | System flags`qty_exceeds_received` discrepancy. Match status is `exception`. Alerts Slack for human escalation.                                                    |
| **5. Dead-Letter Error Recovery**  | Temporarily modify a query parameter to reference a nonexistent column and run.                | Node failure is caught immediately by`2_AP_Error_Handler`. Stack trace is saved to `ap_automation.error_log`, and an alert is posted to `#ap-automation-alerts`. |

---

## 8. Resetting Test Records

To clear test invoices and re-run without idempotency blocks:

```sql
DELETE FROM ap_automation.invoices
WHERE invoice_number = 'INV-2026-8891';
```

All linked invoice line items, match evaluations, and audit records cascade delete automatically.

---

## Project Structure

A recommended repository layout:

```text
.
├── README.md
├── .env
├── .gitignore
├── docker-compose.yml
├── Caddyfile
├── workflows/
│   ├── 1_AP_3-Way_Match_Main.json
│   ├── 2_AP_Error_Handler.json
│   └── 3_AP_PO_GRN_Sync.json
└── sql/
    └── ap_automation_schema.sql
```

### Recommended `.gitignore`

```gitignore
.env
*.log
.n8n/
node_modules/
.DS_Store
```

---

## End-to-End Flow Summary

```text
Gmail
  │
  ▼
Invoice PDF
  │
  ├──► Google Drive Archive
  │
  ▼
Gemini Vision Extraction
  │
  ▼
Schema + Math Validation
  │
  ├── Invalid ──► Slack OCR Alert
  │
  ▼
Idempotent Invoice Insert
  │
  ├── Duplicate ──► Slack Duplicate Notice
  │
  ▼
Invoice Line Storage
  │
  ▼
PO + GRN Lookup
  │
  ▼
Deterministic 3-Way Match
  │
  ├── Auto-Approve ──► ERP Posting ──► Slack Success
  │
  └── Exception ─────► Slack HITL Approval
                            │
                      ┌─────┴─────┐
                      ▼           ▼
                   Approve      Reject
                      │           │
                      ▼           ▼
                Override Log   Rejected Status
```

---

## Operational Notes

- Use **idempotency keys** to prevent duplicate invoice processing.
- Keep deterministic matching logic separate from LLM extraction.
- Treat Gemini output as untrusted input and validate every numeric field before database insertion.
- Maintain a complete audit trail for every automated match and human override.
- Use HTTPS for all externally accessible webhooks.
- Restrict Slack approval actions to authorized users.
- Store secrets in environment variables or a dedicated secrets manager.
- Monitor the n8n error workflow and Supabase `ap_automation.error_log` table regularly.
