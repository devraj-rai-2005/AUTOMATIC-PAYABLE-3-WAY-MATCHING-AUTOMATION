# 🚀 Production-Grade Autonomous Accounts Payable 3-Way Matching Engine

> An enterprise-ready autonomous Accounts Payable (AP) automation platform that ingests vendor invoices, extracts structured data using multimodal AI, performs deterministic Purchase Order (PO) and Goods Received Note (GRN) matching, automatically approves valid invoices, escalates exceptions for human approval, and maintains a complete audit trail.

---

## 🧠 Overview

Manual invoice processing is slow, error-prone, and difficult to audit.

This project automates the complete **Accounts Payable invoice processing lifecycle** using:

- **n8n** for workflow orchestration
- **Google Gemini** for multimodal invoice extraction
- **Supabase PostgreSQL** for transactional persistence
- **Gmail** for invoice ingestion
- **Google Drive** for document archival
- **Slack** for alerts and human-in-the-loop approvals

The system receives invoice PDFs through email, extracts invoice information using Gemini Vision, validates the extracted data, performs an automated **3-way match** against internal PO and GRN records, and routes the invoice according to the matching result.

Invoices that satisfy all configured business rules are automatically approved.

Invoices containing discrepancies are escalated to a human approver through an interactive Slack workflow.

The entire process is persisted and auditable.

---

# 🎯 Key Capabilities

- 📩 Automated invoice ingestion from Gmail
- 📄 PDF invoice processing
- 👁️ Multimodal AI invoice extraction using Gemini
- 🧾 Structured JSON extraction
- ✅ Strict schema and mathematical validation
- 🔐 Database-level idempotency
- 🔄 Automated PO synchronization
- 📦 GRN synchronization
- ⚖️ Deterministic 3-way matching
- 💰 Configurable price and total tolerances
- 🚨 Automatic exception detection
- 👤 Human-in-the-loop approval
- 💬 Interactive Slack approval/rejection
- 📝 Complete audit trail
- 💀 Centralized Dead Letter Queue / error handling
- 🔍 n8n execution-level debugging
- 🗄️ PostgreSQL-backed persistence
- ⏱️ Scheduled PO/GRN reconciliation
- 🔁 Duplicate invoice protection

---

# 🏗️ System Architecture

```text
                         ┌─────────────────────────────┐
                         │     Gmail AP Inbox          │
                         │     PDF Invoice Trigger     │
                         └──────────────┬──────────────┘
                                        │
                                        ▼
                         ┌─────────────────────────────┐
                         │      Google Drive           │
                         │     Invoice Archival        │
                         └──────────────┬──────────────┘
                                        │
                                        ▼
                         ┌─────────────────────────────┐
                         │       Gemini Vision         │
                         │    Invoice Data Extraction  │
                         └──────────────┬──────────────┘
                                        │
                                        ▼
                         ┌─────────────────────────────┐
                         │   Schema + Math Validation  │
                         └──────────────┬──────────────┘
                                        │
                         ┌──────────────┴──────────────┐
                         │                             │
                         ▼                             ▼
                ┌──────────────────┐        ┌─────────────────────┐
                │ Valid Extraction │        │ Invalid Extraction  │
                └────────┬─────────┘        └──────────┬──────────┘
                         │                             │
                         ▼                             ▼
                ┌──────────────────┐           ┌──────────────────┐
                │ Insert Invoice   │           │   Slack Alert    │
                │   Idempotently   │           │   Bad OCR/Data   │
                └────────┬─────────┘           └──────────────────┘
                         │
                         ▼
                ┌──────────────────┐
                │  Duplicate?      │
                └───────┬──────────┘
                        │
                 ┌──────┴──────┐
                 │             │
                YES            NO
                 │             │
                 ▼             ▼
          ┌────────────┐  ┌──────────────┐
          │Slack Notice│  │Insert Lines  │
          └────────────┘  └──────┬───────┘
                                 │
                                 ▼
                    ┌────────────────────────┐
                    │ Fetch PO + GRN Records  │
                    └────────────┬───────────┘
                                 │
                                 ▼
                    ┌────────────────────────┐
                    │ Deterministic 3-Way     │
                    │       Match Engine       │
                    └────────────┬───────────┘
                                 │
                    ┌────────────┴────────────┐
                    │                         │
                    ▼                         ▼
             ┌──────────────┐        ┌────────────────┐
             │ Auto Approve │        │   Exception    │
             └──────┬───────┘        └───────┬────────┘
                    │                        │
                    ▼                        ▼
             ┌──────────────┐        ┌────────────────────┐
             │Update Invoice│        │ Interactive Slack  │
             │Posted to ERP │        │ Approval Request   │
             └──────┬───────┘        └─────────┬──────────┘
                    │                          │
                    ▼                    ┌─────┴─────┐
             ┌──────────────┐             │           │
             │Slack Success │          Approve      Reject
             └──────────────┘             │           │
                                          ▼           ▼
                                  ┌────────────┐ ┌────────────┐
                                  │Override Log│ │  Rejected  │
                                  └────────────┘ └────────────┘
```

---

# 🔄 Workflow Architecture

The platform is divided into **three independent workflows**.

## 1. `1_AP 3-Way Match — Main`

The primary event-driven workflow responsible for:

```text
Invoice Ingestion
       ↓
Document Archival
       ↓
AI Extraction
       ↓
Validation
       ↓
Idempotent Persistence
       ↓
PO / GRN Retrieval
       ↓
3-Way Matching
       ↓
Decision
       ↓
Auto Approval / Human Escalation
```

---

## 2. `2_AP_Error_Handler`

Centralized error-handling workflow.

It acts as the system's **Dead Letter Queue (DLQ)** and captures:

- n8n execution ID
- Workflow name
- Failed node
- Error message
- Stack trace
- Related invoice
- Timestamp
- Execution debugging URL

The error is persisted into PostgreSQL and an actionable Slack alert is generated.

---

## 3. `3_AP_PO_GRN_Sync`

A scheduled background synchronization workflow.

Runs every **15 minutes** and:

1. Reads synchronization watermarks.
2. Fetches updated PO records.
3. Fetches updated GRN records.
4. Upserts records into PostgreSQL.
5. Waits for both synchronization branches.
6. Advances the synchronization watermark.

This keeps the local matching database synchronized with upstream ERP data.

---

# ⚙️ 3-Way Matching Engine

The core business logic is deterministic rather than LLM-driven.

This is intentional.

AI is responsible for understanding the unstructured invoice document.

Business decisions are handled using deterministic rules.

```text
                Invoice
                   │
                   ├──────── Vendor
                   │
                   ├──────── Invoice Number
                   │
                   ├──────── PO Number
                   │
                   └──────── Line Items
                              │
                              ▼
                     ┌─────────────────┐
                     │   Matching      │
                     │     Engine      │
                     └───────┬─────────┘
                             │
                 ┌───────────┼───────────┐
                 ▼           ▼           ▼
                PO          GRN       Invoice
                 │           │           │
                 └───────────┼───────────┘
                             ▼
                         Decision
```

## Matching Rules

### 1. Unit Price Variance

Invoice unit price must remain within **2%** of the PO unit price.

```text
|Invoice Price - PO Price|
-------------------------- ≤ 0.02
          PO Price
```

---

### 2. Quantity / Receipt Validation

The invoiced quantity cannot exceed the quantity received.

```text
Invoiced Quantity ≤ Received Quantity
```

This prevents payment for goods that have not been received.

---

### 3. Total Variance

The invoice total must match the PO/tax calculation within:

```text
MAX($5.00, Total × 1%)
```

Invoices outside the configured tolerance are routed to exception handling.

---

# 🤖 AI Invoice Extraction

Gemini Vision processes the incoming PDF and extracts structured invoice information.

Example output:

```json
{
  "vendor_name": "ACME Industrial Supplies Inc.",
  "invoice_number": "INV-2026-8891",
  "po_number": "PO-10492",
  "invoice_date": "2026-09-12",
  "currency": "USD",
  "subtotal": 510.00,
  "tax_amount": 40.80,
  "total_amount": 550.80,
  "line_items": [
    {
      "line_number": 1,
      "description": "Heavy Duty Steel Flange 2-inch",
      "quantity": 10,
      "unit_price": 45.00,
      "line_total": 450.00
    },
    {
      "line_number": 2,
      "description": "Industrial Rubber Gasket Seal",
      "quantity": 5,
      "unit_price": 12.00,
      "line_total": 60.00
    }
  ]
}
```

The extracted payload is then validated before it reaches the database.

---

# 🛡️ Validation & Reliability

The system does not blindly trust LLM output.

The extraction pipeline validates:

- Required fields
- Data types
- Invoice totals
- Line totals
- Quantity × unit price calculations
- Subtotal consistency
- Structured JSON format

Invalid extraction results are stopped and sent to Slack for investigation.

```text
Gemini
  ↓
Structured JSON
  ↓
Schema Validation
  ↓
Mathematical Validation
  ↓
      ┌──────────────┐
      │              │
    Valid          Invalid
      │              │
      ▼              ▼
 Database         Slack Alert
```

---

# 🔐 Idempotency

Duplicate invoice processing is prevented at the database level.

The invoice table contains:

```sql
CONSTRAINT uq_vendor_invoice
UNIQUE (vendor_id, invoice_number)
```

The insertion process uses:

```sql
ON CONFLICT (vendor_id, invoice_number)
DO NOTHING
```

This means repeated emails or workflow retries cannot create duplicate invoice records.

Duplicate attempts are detected and reported through Slack.

---

# 🗄️ Database Architecture

The PostgreSQL database is organized under:

```text
ap_automation
```

### Core Tables

| Table | Purpose |
|---|---|
| `vendors` | Vendor master data |
| `purchase_orders` | Purchase order headers |
| `po_lines` | PO line items |
| `goods_receipts` | GRN headers |
| `grn_lines` | Received quantities |
| `invoices` | Invoice records |
| `invoice_lines` | Invoice line items |
| `match_results` | Matching audit trail |
| `approvals` | Manual approval records |
| `sync_state` | Synchronization watermarks |
| `error_log` | Centralized workflow errors |

### Helper View

```text
v_po_line_received_totals
```

Aggregates received quantities for each PO line.

---

# 📊 Auditability

Every important decision is persisted.

The system records:

```text
Invoice
   ↓
Extraction
   ↓
Validation
   ↓
Match Result
   ↓
Discrepancies
   ↓
Approval / Rejection
   ↓
Final Status
```

Match results contain:

- Invoice ID
- PO ID
- Overall status
- Vendor match score
- Total variance
- Discrepancies
- Match timestamp

Manual overrides are separately recorded with:

- Invoice ID
- Action
- Approver user ID
- Timestamp

This creates an auditable trail of automated and human decisions.

---

# 👤 Human-in-the-Loop Approval

Invoices that fail deterministic matching are not automatically rejected.

Instead, they enter an approval workflow.

```text
3-Way Match
     │
     ▼
 Exception
     │
     ▼
Slack Approval Request
     │
 ┌───┴────┐
 │        │
 ▼        ▼
Approve  Reject
 │        │
 ▼        ▼
Override  Rejected
 Log
```

The Slack approval interface provides interactive:

- ✅ Approve
- ❌ Reject

actions.

Approval decisions are persisted in PostgreSQL.

---

# 🚨 Centralized Error Handling

Every major workflow is connected to the centralized error handler.

```text
Workflow Failure
       │
       ▼
  Error Trigger
       │
       ▼
 Extract Metadata
       │
       ▼
 PostgreSQL Error Log
       │
       ▼
 Slack Alert
       │
       ▼
 n8n Execution Debug URL
```

This makes failures observable and easier to investigate.

---

# 🔗 Integrations

| Integration | Purpose |
|---|---|
| **n8n** | Workflow orchestration |
| **Supabase** | PostgreSQL database |
| **Google Gemini** | Multimodal invoice extraction |
| **Gmail** | Invoice ingestion |
| **Google Drive** | Invoice archival |
| **Slack** | Alerts and approvals |

---

# 🔑 Credentials

Configure the following credentials inside n8n.

| Credential | Type | Used By |
|---|---|---|
| `Postgres account` | PostgreSQL | Workflows 1, 2, 3 |
| `Slack account` | Slack API | Workflows 1, 2 |
| `Google Gemini API` | Header Auth | Workflow 1 |
| `Gmail account` | Gmail OAuth2 | Workflow 1 |
| `Google Drive account` | Google Drive OAuth2 | Workflow 1 |

### Gemini

```text
Header:
x-goog-api-key: <YOUR_GEMINI_API_KEY>
```

### PostgreSQL

Supports:

```text
Supabase PostgreSQL
Port: 5432
```

or the Supabase transaction pooler:

```text
Port: 6543
```

---

# 🚀 Getting Started

## Prerequisites

Install/configure:

- n8n
- Supabase project
- PostgreSQL database
- Google Cloud / Gemini API
- Gmail account
- Google Drive
- Slack workspace

---

## 1. Clone the Repository

```bash
git clone https://github.com/<your-username>/<repository-name>.git

cd <repository-name>
```

---

## 2. Configure Supabase

Create a Supabase PostgreSQL database.

Open:

```text
Supabase → SQL Editor
```

Execute the provided database schema.

The schema creates:

```text
ap_automation
```

and all required tables, indexes, constraints, and views.

---

## 3. Configure n8n Credentials

Add:

```text
Postgres account
Slack account
Google Gemini API
Gmail account
Google Drive account
```

with the required scopes and permissions.

---

## 4. Import the n8n Workflows

Import the three workflows into n8n:

```text
1_AP 3-Way Match — Main
2_AP_Error_Handler
3_AP_PO_GRN_Sync
```

---

## 5. Configure Error Workflow

In:

```text
1_AP 3-Way Match — Main
```

set:

```text
Error Workflow → 2_AP_Error_Handler
```

Do the same for:

```text
3_AP_PO_GRN_Sync
```

---

## 6. Configure Slack Interactive Webhook

Configure the Slack application's Interactive Components request URL:

```text
/webhook/slack-ap-approval
```

This endpoint receives the approval/rejection action from Slack.

---

## 7. Activate Workflows

Activate:

```text
1_AP 3-Way Match — Main
2_AP_Error_Handler
3_AP_PO_GRN_Sync
```

The system is now ready for testing.

---

# 🧪 Testing

Before sending an invoice, seed the database with a vendor, PO, and GRN.

Example test scenario:

```text
Vendor:
ACME Industrial Supplies Inc.

PO:
PO-10492

GRN:
GRN-9901

Invoice:
INV-2026-8891
```

Expected invoice:

```text
Subtotal:     $510.00
Tax:           $40.80
Total:        $550.80
```

Expected line items:

```text
Line 1
10 × $45.00 = $450.00

Line 2
5 × $12.00 = $60.00
```

Expected result:

```text
Schema Validation       → PASS
Price Validation        → PASS
Quantity Validation     → PASS
Total Validation        → PASS
3-Way Match             → PASS
Final Status             → Auto Approved
```

---

# 🔁 Testing Duplicate Invoices

The system intentionally blocks duplicate invoice numbers for the same vendor.

To reset the test invoice:

```sql
DELETE FROM ap_automation.invoices
WHERE invoice_number = 'INV-2026-8891';
```

Associated invoice records cascade according to the configured foreign-key relationships.

---

# 🧪 Suggested Test Cases

A production-oriented test suite should include:

| Test | Expected Result |
|---|---|
| Valid invoice | Auto approve |
| Duplicate invoice | Duplicate notification |
| Invalid PDF extraction | Slack extraction alert |
| Missing PO | Exception |
| Price > 2% variance | Exception |
| Invoice quantity > GRN quantity | Exception |
| Total variance > tolerance | Exception |
| Slack approval | Manual override logged |
| Slack rejection | Invoice rejected |
| Workflow node failure | Error workflow triggered |
| PO update | Local PO synchronized |
| GRN update | Local GRN synchronized |

---

# 📈 Production Reliability Features

This project implements several important production patterns:

### Idempotency

Database constraints prevent duplicate invoice creation.

### Deterministic Business Logic

Financial approval decisions are based on explicit matching rules rather than LLM reasoning.

### Human-in-the-Loop

Exceptions are routed to authorized human approval instead of silently failing.

### Audit Trail

Matching results and manual overrides are persisted.

### Centralized Error Handling

Workflow failures are captured in a centralized error pipeline.

### Dead Letter Queue

Failed executions can be investigated without losing the original error context.

### Data Archival

Original invoices are backed up to Google Drive.

### Scheduled Synchronization

PO and GRN data are periodically reconciled.

### Separation of Concerns

Ingestion, error handling, and ERP synchronization are separated into independent workflows.

---

# 📁 Suggested Repository Structure

```text
.
├── README.md
│
├── workflows/
│   ├── 1_AP_3-Way_Match_Main.json
│   ├── 2_AP_Error_Handler.json
│   └── 3_AP_PO_GRN_Sync.json
│
├── database/
│   ├── schema.sql
│   └── seed.sql
│
├── docs/
│   ├── architecture.md
│   ├── matching-rules.md
│   └── deployment.md
│
├── test-data/
│   ├── invoices/
│   └── expected-results/
│
└── .env.example
```

---

# 🔒 Security Considerations

Never commit secrets directly into the repository.

Do not commit:

```text
GEMINI_API_KEY
SLACK_BOT_TOKEN
GOOGLE_OAUTH_CREDENTIALS
DATABASE_PASSWORD
```

Use:

- n8n credential management
- environment variables
- Supabase security controls
- least-privilege OAuth scopes
- restricted Slack permissions

For production deployments, access to financial data and approval actions should be restricted to authorized users.

---

# 📊 End-to-End Flow

The complete system can be summarized as:

```text
                    Vendor
                      │
                      ▼
                Gmail Invoice
                      │
                      ▼
               PDF Processing
                      │
                      ▼
              Google Drive Backup
                      │
                      ▼
              Gemini Vision AI
                      │
                      ▼
             Structured JSON
                      │
                      ▼
          Schema + Math Validation
                      │
                      ▼
              Idempotent Insert
                      │
                      ▼
             Fetch PO + GRN
                      │
                      ▼
            3-Way Match Engine
                      │
             ┌────────┴────────┐
             │                 │
             ▼                 ▼
        Auto Approve       Exception
             │                 │
             ▼                 ▼
        Posted Status     Slack Approval
                               │
                         ┌─────┴─────┐
                         │           │
                      Approve      Reject
                         │           │
                         ▼           ▼
                    Override      Rejected
                       Log
```

---

# 🎯 Business Impact

The platform is designed to reduce manual AP operations by automating:

```text
Invoice Collection
        ↓
Data Extraction
        ↓
Validation
        ↓
PO Matching
        ↓
Receipt Verification
        ↓
Approval Routing
        ↓
Audit Logging
```

This provides a scalable foundation for automated invoice processing while keeping financial decision-making deterministic and auditable.

---

# 🧠 Design Philosophy

The system follows a simple principle:

> **Use AI for unstructured understanding. Use deterministic software for financial decisions.**

Gemini handles the difficult task of understanding invoice documents.

The matching engine handles the actual financial validation.

n8n coordinates the entire process.

PostgreSQL provides persistence and auditability.

Slack provides human intervention when automation reaches an exception.

---

# 🏆 Project Highlights

This project demonstrates practical implementation of:

- AI-powered document processing
- Multimodal LLM integration
- Workflow automation
- Event-driven architecture
- Human-in-the-loop systems
- Database design
- Idempotent processing
- Deterministic business rules
- Exception handling
- Dead-letter workflows
- Audit logging
- Scheduled data synchronization
- External API integrations
- Production-oriented n8n architecture

---

# 🛣️ Future Improvements

Potential extensions include:

- ERP write-back integration
- Vendor confidence scoring
- Multi-currency support
- Multi-company AP processing
- Advanced fraud detection
- Invoice anomaly detection
- Vendor onboarding automation
- Approval hierarchy based on invoice amount
- Role-based Slack approvals
- Observability dashboard
- Prometheus/Grafana metrics
- Automated reconciliation reports
- OCR fallback provider
- Invoice classification
- Payment scheduling
- Multi-tenant architecture

---

# 📜 License

This project is available under the license specified in this repository.

---

# 👨‍💻 Author

**DEV**

AI Engineer | Agentic AI | Automation | LLM Systems

---

⭐ If you found this project useful, consider giving the repository a star.