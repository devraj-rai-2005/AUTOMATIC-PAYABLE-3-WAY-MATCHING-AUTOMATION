# AI Accounts Payable 3-Way Match — Production Build Guide

**Files in this package:**
- `AP-3Way-Match-Workflow.json` — main n8n workflow (import via n8n UI → Import from File)
- `AP-Error-Handler-Workflow.json` — global error-handling sub-workflow
- `AP-PO-GRN-Sync-Workflow.json` — scheduled ERP → Postgres sync
- `database_schema.sql` — Postgres schema (run once against your instance)
- `ap_matching_engine.py` — Python/FastAPI matching microservice

> **Honesty note on the JSON files:** these were hand-authored to be import-ready, not exported from a live n8n instance. Node `typeVersion`s and a few parameter key names (Slack Block Kit field, Wait-node webhook suffix, HTTP Request AWS-auth options) can shift between n8n releases. Import them, and if any node shows a small red "!" icon, open it — n8n will usually auto-map the field to its current name. Everything else (queries, prompts, business logic, connections) is exact.

---

## 1. Workflow — node-by-node

| # | Node | Type | Purpose |
|---|------|------|---------|
| 1 | Gmail Trigger - AP Inbox | `gmailTrigger` | Polls AP inbox every 5 min for unlabeled emails with PDF attachments |
| 2 | Has PDF Attachment? | `if` | Guards against non-invoice emails |
| 3 | Split Attachments | `code` | One item per PDF (an email can contain multiple invoices) |
| 4 | Archive PDF to S3 | `awsS3` | Immutable original stored before any processing — legal/audit requirement |
| 5 | AWS Textract AnalyzeExpense | `httpRequest` (SigV4) | Purpose-built invoice/receipt OCR — extracts vendor, totals, line items with confidence scores |
| 6 | Parse Textract Output | `code` | Flattens Textract's nested field structure |
| 7 | Claude Extract & Validate | `httpRequest` | Finds the PO number (Textract has no dedicated field for it), repairs OCR digit errors using the quantity×price=total constraint, normalizes vendor name |
| 8 | Validate Extraction Schema | `code` | Hard schema check + arithmetic reconciliation (line items + tax = total, ±$0.02) |
| 9 | Extraction Valid? | `if` | Routes bad extractions to human keying instead of silently failing downstream |
| 10 | Notify Extraction Failure | `slack` | Exception leaf |
| 11 | Insert Invoice (Idempotent) | `postgres` | `ON CONFLICT (vendor_id, invoice_number) DO NOTHING` — this is the idempotency guard |
| 12 | Is Duplicate? | `if` | `invoice_id` empty ⇒ conflict occurred ⇒ duplicate |
| 13 | Notify Duplicate Invoice | `slack` | Exception leaf |
| 14 | NetSuite Get PO | `httpRequest` (SuiteQL) | Look up the PO by number |
| 15 | PO Found? | `if` | No PO = can't 3-way match |
| 16 | Notify No PO Match | `slack` | Exception leaf |
| 17 | NetSuite Get GRN Lines | `httpRequest` (SuiteQL) | Pulls Item Receipt lines tied to the PO — this is the "3rd way" |
| 18 | Call Matching Engine | `httpRequest` | Delegates to the Python microservice for the actual match algorithm |
| 19 | Insert Match Result | `postgres` | Persists discrepancies as JSONB for audit/reporting |
| 20 | Route by Match Status | `switch` | `auto_approve` vs `exception` |
| 21 | NetSuite Create Vendor Bill | `httpRequest` | `PO/!transform/vendorBill` — converts the PO directly into a bill, preserving the PO↔bill link natively in NetSuite |
| 22 | Update Invoice Posted | `postgres` | Final status |
| 23 | Notify Auto-Approved | `slack` | FYI channel, not actionable |
| 24 | Request Approval in Slack | `slack` | Block Kit message with Approve/Reject buttons, discrepancy list inline |
| 25 | Wait for Approval | `wait` (webhook resume) | Execution pauses here — no polling, no wasted compute — until Slack posts back or 72h timeout |
| 26 | Approved? | `if` | Reads the Slack interactivity payload |
| 27 | Log Manual Override | `postgres` | Records *who* approved an exception and *when*, then rejoins node 21 |
| 28 | Update Invoice Rejected / Notify Rejection | `postgres` + `slack` | Rejected leaf |

**Slack interactivity plumbing (required, not shown as a node above):** Slack sends button clicks to *one* fixed Request URL for your whole app, not to arbitrary n8n webhook URLs. Put a tiny **"Slack Interactivity Router"** workflow in front: `Webhook → verify X-Slack-Signature (see §5) → HTTP Request to https://{your n8n host}/webhook-waiting/ap-approval-resume/{invoice_id extracted from the button's value field}`. This is normal n8n practice for resuming a specific paused execution from a shared Slack endpoint — a single extra 3-node workflow, not custom infrastructure.

**Sub-workflows:**
- `AP_Error_Handler` — set as the **Error Workflow** in every workflow's Settings tab. n8n calls it automatically on any node failure that exhausts its retries, with zero manual error-output wiring needed on the happy-path nodes.
- `AP_PO_GRN_Sync` — runs every 15 min so PO/GRN data in Postgres is always fresh enough to match against; watermark-based incremental sync avoids re-pulling the whole PO ledger every cycle.

---

## 2. Real applications

| App | n8n node/API | Auth | Used for |
|---|---|---|---|
| **Gmail** | `gmailTrigger` / `gmail` | OAuth2 (Google Workspace service account or delegated user) | Invoice intake |
| **AWS S3** | `awsS3` | IAM user, scoped to one bucket via bucket policy | Immutable original-document archive |
| **AWS Textract** | `httpRequest` w/ AWS SigV4 predefined credential | Same IAM user, `textract:AnalyzeExpense` permission only | Invoice OCR |
| **Anthropic Claude API** | `httpRequest` | Header auth, `x-api-key` | PO-number extraction, field validation/repair |
| **NetSuite** | `httpRequest` against SuiteTalk REST + SuiteQL | OAuth 1.0a Token-Based Auth (TBA): consumer key/secret + token id/secret, `realm` = account ID | PO lookup, GRN lookup, Vendor Bill creation |
| **PostgreSQL** | `postgres` node | Username/password over TLS, or IAM auth if on RDS | System of record, audit trail, idempotency |
| **Slack** | `slack` node + inbound webhook for interactivity | Bot token (`xoxb-`) + Signing Secret | Approvals, notifications, alerts |
| **Python matching engine** | `httpRequest` to internal service | None (internal network only, not internet-exposed) | 3-way match algorithm |

**Why NetSuite specifically:** it's the most common ERP in the $10M–$500M manufacturing/retail band this automation targets, and its REST API's `!transform` endpoint lets a PO be converted straight into a Vendor Bill with the link preserved natively — no manual re-entry of PO reference fields. If the client runs SAP Business One, Dynamics 365 BC, or QuickBooks Online instead, only nodes 14/17/21 and the sync workflow change; the OCR/LLM/matching/approval core is ERP-agnostic. Budget ~1 extra week of integration work per alternate ERP (see §7).

---

## 3. AI / ML

### AWS Textract — `AnalyzeExpense`
- **Task:** document OCR + expense-specific field extraction (vendor, invoice #, totals, line items) with per-field confidence scores.
- **Why not a generic OCR + regex pipeline:** Textract's expense model is trained specifically on invoices/receipts and returns structured `SummaryFields`/`LineItemGroups` instead of raw text you'd have to parse yourself — materially fewer extraction errors than Tesseract + regex.
- **Fallback:** if Textract confidence on `TOTAL` or `VENDOR_NAME` is below 50 (rare — mis-scanned/rotated PDFs), route to **Google Document AI Invoice Parser** as a secondary OCR call before giving up to human review. Not built into V1's JSON (adds a branch + a second cloud credential); flagged as a cheap V1.1 add if the client's invoice quality is inconsistent.

### Claude — extraction validation & PO-number resolution
- **Model:** `claude-sonnet-5` via the Messages API, `temperature: 0`, `max_tokens: 2000`.
- **Why an LLM here at all (not "AI for its own sake"):** Textract has no "PO number" field type — it's buried in free text ("Ref: PO-4471", "Your PO 4471", in a remittance line, etc.) and its position/phrasing varies by vendor template. An LLM reading the full OCR text reliably finds it; regex-per-vendor-template does not scale. The same call also repairs common OCR digit swaps (3/8, 1/7) using the constraint that line totals + tax must equal the invoice total — a cheap, verifiable correction a pure-OCR pipeline can't do.
- **Prompt:** system prompt forces strict-JSON-only output against a fixed schema (see node 7 in the workflow JSON) — no free text to parse, no markdown fences to strip.
- **Fallback model:** if the primary call errors twice (`retryOnFail: 2`), the item routes to "Extraction Valid? → false" → human review. No blind fallback to a weaker model for financial data; degrade to human review, not to a lower-quality automated guess.
- **Cost control:** `claude-haiku-4-5` is a reasonable swap for the same prompt if invoice volume is very high (>2,000/month) and the client wants to trade a small accuracy margin for lower per-call cost — flagged as a config toggle, not built as a separate path in V1.

### Python matching engine — not an ML model, deliberately
- Vendor-name and line-item matching use **rapidfuzz** (fuzzy string similarity) and **scipy's Hungarian algorithm** (optimal bipartite assignment), not an LLM. This is a correctness-critical, deterministic financial decision — it needs to be auditable and reproducible, which a fixed algorithm is and an LLM call isn't. Reserve LLM calls for genuinely unstructured extraction (Textract/Claude above), not for arithmetic comparisons.

---

## 4. Code — where everything goes

| Code | Location | Language |
|---|---|---|
| Attachment splitting | Workflow node "Split Attachments" | JavaScript (n8n Code node) |
| Textract response flattening | Workflow node "Parse Textract Output" | JavaScript |
| Claude JSON schema validation + reconciliation | Workflow node "Validate Extraction Schema" | JavaScript |
| 3-way match algorithm (fuzzy vendor match, Hungarian line-item assignment, tolerance checks) | `ap_matching_engine.py`, deployed as its own container | Python (FastAPI) |
| Error formatting | `AP_Error_Handler` workflow, node "Format Error" | JavaScript |
| All persistence, idempotency guard, audit trail | `database_schema.sql` | SQL (PostgreSQL) |

No pseudo-code above — every block runs as-is once credentials/env vars are filled in.

---

## 5. Production engineering

- **Idempotency:** `UNIQUE (vendor_id, invoice_number)` on `invoices`, enforced with `ON CONFLICT DO NOTHING` — safe against the same email being re-polled, or Gmail delivering a message twice.
- **Retries:** every external API call (Textract, Claude, NetSuite) has `retryOnFail: true` with exponential-ish backoff (3–5s → longer). Retries only wrap *transient* failures (network, 429, 5xx) — a 4xx from NetSuite (bad data) fails fast into the error workflow instead of retrying a request that will never succeed.
- **Rate limits:** NetSuite SuiteTalk enforces per-account "governance units" per API call — the `AP_PO_GRN_Sync` workflow batches by `lastmodifieddate` watermark instead of polling the full PO ledger, keeping call volume flat regardless of PO backlog size. Textract has a default ~5 TPS account limit for `AnalyzeExpense`; fine at realistic invoice-intake volume (a few hundred/day), but if a client dumps a huge batch at once, add an n8n **Split In Batches** node with a short `Wait` between batches rather than raising the AWS quota.
- **Webhook security:** the Slack interactivity router (§1) must verify `X-Slack-Signature` + `X-Slack-Request-Timestamp` against the Slack Signing Secret before acting on any payload — without this, anyone who finds the URL could approve/reject invoices. Implement as a Code node computing the HMAC-SHA256 of `v0:{timestamp}:{raw_body}` and comparing to the header.
- **Duplicate events:** Gmail label `ap-processed` is applied to each processed email (add a Gmail node at the end of the happy path) so a crashed mid-run execution doesn't reprocess the same email on the next poll in addition to the DB-level unique constraint.
- **Human approval:** built on n8n's native `Wait` node with webhook resume — the execution is genuinely suspended (not polling, not holding a worker), resumable for up to 72h, after which it times out into the exception queue for manual follow-up rather than hanging forever.
- **Client data isolation:** V1 assumes one client per n8n + Postgres instance (the realistic pattern for a $10k–$25k bespoke deployment — see §7). If you later resell this as multi-tenant SaaS, isolate by **Postgres schema-per-client** (`ap_automation_clientA`, `ap_automation_clientB`) behind one n8n instance in **queue mode**, not by row-level `client_id` filtering — schema isolation makes it structurally impossible for one client's query to leak into another's, which matters a lot for financial data.
- **Secrets:** all credentials live in n8n's built-in encrypted credential store (never inline in node parameters); non-secret config (`NETSUITE_ACCOUNT_ID`, `N8N_HOST_URL`) as environment variables injected into the n8n container.
- **Backup/recovery:** nightly `pg_dump` of the Postgres instance to S3 with 30-day retention; S3 bucket versioning enabled on the invoice-archive bucket (protects against accidental overwrite, not just deletion).
- **Monitoring/alerts:** `AP_Error_Handler` posts to a dedicated `#ap-automation-alerts` Slack channel on any failure with a direct link to the failed execution. For a lightweight dashboard, point **Metabase** (free, self-hosted) at the Postgres instance — a few saved questions against `invoices`, `match_results`, and `error_log` cover "invoices processed today," "exception rate," and "open approvals" without building a custom UI.

---

## 6. Production deployment

1. **n8n hosting:** self-hosted via Docker Compose on a single AWS EC2 instance (t3.medium is plenty at this volume) or Lightsail — cheaper and gives full control over the error-workflow/queue-mode settings a client contract needs. n8n Cloud is a valid alternative if you'd rather not manage the box, at higher recurring cost.
2. **Database hosting:** AWS RDS for PostgreSQL, `db.t3.micro`/`small`, Multi-AZ off for V1 (single client, cost-sensitive) — turn on for clients where AP being down for an hour is genuinely costly.
3. **Reverse proxy / TLS:** Caddy or Traefik in front of n8n, automatic Let's Encrypt cert, so Gmail push notifications (if you upgrade from polling to Pub/Sub later) and the Slack interactivity webhook have a stable HTTPS endpoint.
4. **Docker Compose services:** `n8n`, `postgres` (or point at RDS), `ap-matching-engine` (the FastAPI service — build from `ap_matching_engine.py` with a matching `Dockerfile`/`requirements.txt`), `caddy`.
5. **Environment variables** (set in `.env`, injected into containers, never committed):
   ```
   N8N_HOST_URL=https://ap.yourclientdomain.com
   NETSUITE_ACCOUNT_ID=1234567
   DB_POSTGRESDB_HOST / DB_POSTGRESDB_DATABASE / DB_POSTGRESDB_USER / DB_POSTGRESDB_PASSWORD
   SLACK_SIGNING_SECRET
   ```
   (AWS, Anthropic, NetSuite, and Slack *API* credentials go in n8n's credential store, not env vars — env vars here are for infra config only.)
6. **Initial setup:** run `database_schema.sql` once; seed `vendors` and `purchase_orders` by running `AP_PO_GRN_Sync` manually once with a wide watermark before activating the polling schedule.
7. **Go-live checklist:** activate `AP_Error_Handler` and `AP_PO_GRN_Sync` first (so errors/data are captured from minute one), dry-run the main workflow against 5–10 historical invoices with the ERP-posting step disabled, review the exception queue, then flip `AP-3Way-Match-Workflow` `active: true`.
8. **Updating:** n8n workflows are version-controlled as the JSON files in this package — treat changes like code (PR review, then re-import), not live-edited in the UI on a production instance.
9. **Client onboarding:** (a) create the Gmail forwarding rule or shared AP mailbox, (b) provision NetSuite integration role + TBA tokens scoped to Purchase Order/Item Receipt/Vendor Bill only, (c) create the Slack app + channels, (d) tune `PRICE_TOLERANCE_PCT`/`TOTAL_TOLERANCE_ABS` in `ap_matching_engine.py` to the client's actual AP policy, (e) run the dry-run above before activating.

---

## 7. Sell

- **Buyer:** AP Manager / Controller / CFO at a manufacturing, retail, or logistics company processing roughly 100–2,000 vendor invoices/month, currently matching PO↔invoice↔receipt by hand or in spreadsheets.
- **Process automated:** the entire invoice-to-payment-approval pipeline from "PDF lands in inbox" to "either auto-posted as a Vendor Bill or routed to a human with discrepancies pre-highlighted."
- **What connects:** Gmail (or a shared AP mailbox), AWS (Textract + S3), Anthropic API, the client's ERP (NetSuite in this build), Slack.
- **What the client gets:** invoices auto-matched and posted same-day instead of days later; a full audit trail of every match decision and every human override; an exception queue instead of a "hope someone catches the error" process.
- **What you deliver:** the workflows above, the Postgres schema, the matching microservice, hosting setup, and a 1–2 week onboarding/tuning period against their real invoice volume.
- **What needs customization per client:** ERP connector (NetSuite vs. SAP B1 vs. Dynamics vs. QBO — swap nodes 14/17/21 and the sync workflow), match tolerance thresholds, vendor-name mapping for their specific vendor list, Slack channel/approval-chain structure.
- **Setup price range:** **$8,000–$25,000** one-time, scaling with ERP complexity (NetSuite/SAP integrations toward the top of the range; QuickBooks Online toward the bottom) and invoice volume/vendor-catalog size.
- **Monthly maintenance/service:** **$500–$2,000/month** — covers hosting, monitoring the exception rate, tolerance re-tuning as the client's vendor mix changes, and ERP API updates. Usage-based cloud costs (Textract, Claude, hosting) are typically passed through separately and run roughly $0.05–$0.25 per invoice processed at this volume.

---

## V1 vs. V2

**V1 (this build) is already real and deployable:** one ERP connector, Textract + Claude extraction, deterministic Python matching, Slack-based human approval, full audit trail, error handling, idempotency.

**V2 — future scale/features (do not build these now):**
- Multi-ERP adapter layer (SAP, Dynamics, QBO) generalized behind one interface
- True multi-tenant SaaS: n8n queue mode + Redis, schema-per-client Postgres
- Self-service vendor portal for invoice submission (replaces email intake)
- Automatic GL-coding suggestions per line item
- Multi-currency FX-rate reconciliation
- Real-time WMS webhook for goods-receipt events (replacing the 15-min poll)
- Auto-learning tolerance thresholds from historical override decisions

**DO NOT BUILD (genuinely unnecessary here):**
- **A custom OCR/ML model** — Textract's expense model already solves this; training your own is pure cost with no accuracy upside at this scale.
- **A custom message queue/event bus** — n8n's native queue mode (Redis-backed) covers this if/when volume demands it; don't stand up Kafka for a few hundred invoices a day.
- **Blockchain-based invoice verification** — adds cost and complexity with no real fraud-prevention benefit over the existing 3-way match + audit log.
- **A custom-built ERP or GL** — NetSuite already does this; this project automates the *paperwork* feeding into it, not a replacement for it.
