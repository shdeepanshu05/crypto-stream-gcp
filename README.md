# Real-Time Crypto Market Analytics & Anomaly Detection on GCP

A production-style data platform on Google Cloud that ingests cryptocurrency market data through streaming and scheduled batch pipelines, cleans it through **Bronze → Silver → Gold** layers, gates batch processing with **data-quality checks**, detects **market anomalies** with explainable statistics, and serves an analytics dashboard.

The platform uses dedicated least-privilege service accounts, and no service account keys are required anywhere, including CI/CD.

![CI](https://github.com/shdeepanshu05/crypto-stream-gcp/actions/workflows/ci.yml/badge.svg)

---

## Results at a glance

| | |
|---|---|
| **Historical streaming validation (~10 h)** | 844,336 trades reconciled Bronze → Silver by key, 0 missing |
| **Historical streaming latency** | Silver approximately 1 second behind the market during the validation run |
| **Batch pipeline** | Every 30 minutes, approximately 2 minutes per run |
| **Data quality** | 9 checks across 5 dimensions, gating downstream processing |
| **Anomaly detection** | Market drops detected within approximately 9 minutes during validation |
| **CI/CD** | Keyless GitHub Actions deployment via Workload Identity Federation |
| **Automated testing** | Python unit tests executed through GitHub Actions |
| **Dashboard analytics** | Price, trading volume, USD traded value, trade count, buy/sell activity and anomalies |
| **Architecture decisions documented** | 13 Architecture Decision Records |

**Execution modes:** Streaming ingestion and scheduled batch ELT are separate execution paths. The Coinbase streaming pipeline can be operated independently of the scheduled batch pipeline.

---

## Architecture

```mermaid
flowchart TD
    subgraph Sources
        CB[Coinbase WebSocket<br/>live trades]
        CG[CoinGecko API<br/>prices every 10 min]
        FX[Frankfurter / ECB<br/>FX rates daily]
    end

    CB & CG & FX --> PUB[Publishers on Cloud Run<br/>versioned message envelope]
    PUB --> PS[(Pub/Sub topics)]

    PS -->|BigQuery subscriptions| BR[(Bronze<br/>raw JSON + message_id)]
    PS -->|GCS subscription| AR[(Raw archive<br/>Cloud Storage)]

    PS -->|stream| DF[Dataflow<br/>validate · dedup · quarantine]
    DF --> SVT[(Silver: trades)]

    SCH[Cloud Scheduler<br/>every 30 min] --> WF[Workflows: elt-pipeline]
    BR --> WF
    WF -->|SQL MERGE| SVB[(Silver: snapshots, FX)]
    SVT & SVB --> GOLD[(Gold: 1-min candles USD/INR)]

    GOLD --> DQ{dq-runner<br/>9 checks}
    DQ -->|pass| AN[(Gold: anomalies)]
    DQ -->|fail| STOP[Run stops + alert]

    GOLD --> DV[Dashboard serving views<br/>prices · volume · pipeline status]
    DV & AN --> DS[Looker Studio dashboard]
```

**Cross-cutting:** Terraform for infrastructure provisioning · Cloud Monitoring alerts · GitHub Actions CI/CD · dedicated service accounts · Workload Identity Federation.

---

## Data sources

| Source | Data | Cadence | Path |
|---|---|---|---|
| Coinbase WebSocket | BTC-USD, ETH-USD trades | Real time when streaming is running | Pub/Sub → Dataflow → `silver.trades` |
| CoinGecko `/coins/markets` | Price, market cap, 24h volume | Every 10 min | Pub/Sub → Bronze → SQL MERGE |
| Frankfurter (ECB rates) | USD → INR and other FX | Business days | Pub/Sub → Bronze → SQL MERGE |

Market data provided by [CoinGecko](https://www.coingecko.com).

---

## How it works

### Bronze: raw and replayable

Pub/Sub **BigQuery subscriptions** land every message as raw JSON with `message_id` and `publish_time`, with no custom landing code to maintain.

A second subscription archives messages to Cloud Storage for replay and historical recovery.

### Silver: clean and deduplicated

- **Streaming (Dataflow):** Parses the message envelope, validates fields, sends bad records to `silver.trades_quarantine` with the error and raw payload, and deduplicates per trade because Pub/Sub provides at-least-once delivery.
- **Batch (SQL MERGE):** CoinGecko snapshots are insert-only because they represent facts at a point in time. FX rates are upserted using SCD Type 1.

### Gold: shaped for questions

- `ohlcv_1m`: 1-minute candles containing open, high, low, close, volume, USD traded value, VWAP and trade count. Rebuilt over a 3-day window with upserts so late trades can be incorporated and reruns remain idempotent.
- `ohlcv_1m_inr`: An **as-of join** to FX validity ranges built with `LEAD()`, because ECB publishes no weekend rates.
- `anomalies`: Stores detected market anomalies using explainable statistical rules.
- `dash_asset_prices`: Dashboard-facing asset price and currency information.
- `dash_pipeline_status`: Dashboard-facing pipeline and data-quality status.
- `dash_trading_volume`: A 90-day dashboard view exposing per-minute crypto volume, USD traded value, trade count, VWAP and taker buy/sell volume.

The trading-volume view reads from the existing `gold.ohlcv_1m` table. It does not introduce another ingestion pipeline or duplicate the underlying Gold data.

### Data quality gate

The `dq-runner` Cloud Run Job executes all SQL checks from `sql/dq/`.

Each check is a SQL file returning exactly **one row** with the following columns:

| Column | Description |
|---|---|
| `check_name` | Unique name of the validation |
| `layer` | Data layer being checked |
| `severity` | `error` or `warn` |
| `failed_count` | Number of failing records; zero means pass |
| `details` | Human-readable validation result |

The runner stores results in `ops.dq_results` before deciding, logs structured JSON with severity, and exits non-zero when a blocking check fails.

A blocking DQ failure stops the downstream anomaly-processing step in the workflow. The preceding Gold SQL transformations have already executed, so the dashboard should use the DQ status when interpreting data quality.

**Nine checks across five dimensions:**

- Uniqueness
- Validity
- Consistency
- Freshness
- Reconciliation

The new `gold_ohlcv_volume_consistency` check validates that total traded volume equals taker buy volume plus taker sell volume, while also checking for NULL and negative volume metrics.

### Anomaly detection

Three explainable z-score rules, calibrated on real data:

| Rule | Baseline | Flags when |
|---|---|---|
| `price_jump` | Trailing 24 h of 10-min returns | \|z\| > 4 (HIGH > 6) |
| `volume_surge` | Trailing 60 min of log(volume), ≥ 40 bars | z > 3 (HIGH > 4) |
| `divergence_break` | CoinGecko vs Coinbase VWAP | Gap > 0.5% + recent 5-min move |

Baselines **exclude the current point** so a spike cannot hide itself, and use time-based windows.

Each flag explains itself, for example: *"-1.936% in 9 min; typical move 0.246%."*

---

## Dashboard and analytics

The dashboard is built using **Looker Studio** with BigQuery as its data source.

It uses Gold-layer serving tables and views rather than querying raw Bronze or Silver data directly.

### Dashboard data sources

| BigQuery object | Purpose |
|---|---|
| `gold.dash_pipeline_status` | Pipeline health and DQ status |
| `gold.dash_asset_prices` | Asset prices and exchange rates |
| `gold.dash_trading_volume` | Trading volume and market activity |
| `gold.ohlcv_1m_inr` | OHLCV information in INR |
| `gold.anomalies` | Detected market anomalies |

### Trading-volume analytics

The `gold.dash_trading_volume` view exposes:

| Metric | Description |
|---|---|
| `base_volume` | Total quantity of the cryptocurrency traded |
| `quote_volume_usd` | Total traded value in USD |
| `trade_count` | Number of trades in the minute |
| `taker_buy_volume` | Quantity associated with taker-buy trades |
| `taker_sell_volume` | Quantity associated with taker-sell trades |
| `vwap` | Volume-weighted average price |

Suggested dashboard visualizations:

- BTC and ETH trading volume over time.
- USD traded value over time.
- Trade count per minute.
- Taker buy volume versus taker sell volume.
- Market anomalies and asset prices.

**Note:** BTC volume and ETH volume represent different base-asset units. Use product-level filtering or breakdowns when comparing them.

---

## Security model

- **Service accounts only** for application work; the owner account is used for setup only.
- **Least privilege at resource level:** roles on a topic, dataset or job, not the project, wherever possible.
- **No keys:** local work uses service account impersonation; cloud services use attached identities; GitHub Actions uses Workload Identity Federation.

| Service account | Purpose |
|---|---|
| `sa-tf-provisioner` | Terraform plan/apply |
| `sa-ingest-run` | Publish to Pub/Sub topics |
| `sa-pubsub-bq-writer` / `sa-pubsub-gcs-writer` | Land messages in Bronze / archive |
| `sa-dataflow-worker` | Streaming pipeline |
| `sa-orchestrator` | Workflows, SQL MERGEs, DQ runner |
| `sa-scheduler` | Trigger scheduled jobs |
| `sa-cicd-deployer` | CI/CD deploys through WIF, restricted to this repository's `main` branch |

One documented exception: the Looker Studio report reads Gold views using the owner's credentials, because a personal Google account cannot use Looker Studio service account credentials ([ADR-0012](docs/adr/0012-dashboard-looker-studio-owner-credentials.md)).

---

## Monitoring

| Alert | Catches |
|---|---|
| Workflow execution **FAILED** | Loud failures |
| Cloud Run job **ERROR** logs | Which DQ check failed, and why |
| **No successful run for 90 min** | Silent absence: a paused scheduler or broken trigger |

---

## CI/CD and automated testing

GitHub Actions provides automated infrastructure validation, Python checks and a separate deployment workflow.

| Workflow | Trigger | Does | GCP access |
|---|---|---|---|
| `ci.yml` | Every PR and push to `main` | Terraform formatting, Terraform validation, Ruff checks and Dataflow unit tests using pytest | None |
| `deploy-dq-runner.yml` | Push to `main` affecting runner paths or manual trigger | Build image → Artifact Registry (tagged with commit SHA) → update Cloud Run Job | `sa-cicd-deployer` via WIF |

### CI checks

The Python job:

1. Installs Python 3.12.
2. Installs Dataflow dependencies.
3. Runs Ruff checks.
4. Executes `dataflow/tests/` using pytest.

The Terraform job:

1. Checks Terraform formatting.
2. Initializes Terraform without the remote backend.
3. Validates the Terraform configuration.

Existing Dataflow unit tests cover:

- Deduplication of redelivered trades within the configured horizon.
- Reprocessing after the deduplication horizon.
- BigQuery row schema and decimal precision.
- Quarantine row schema.

The WIF provider accepts only tokens from **this repository** on the **`main` branch**. No service account keys are stored in GitHub.

---

## Key findings

- **Fat tails:** 2–3 returns per coin beyond 4σ in 243 points, where a normal distribution predicts about zero.
- **Volatility clustering:** after a jump, the baseline widens and the next move must be larger to count.
- **BTC and ETH move together:** every price event hit both coins, but with different severities, because each is scored against its own volatility.
- **Short baselines mislead at night:** a 15-min volume baseline flagged 24 "surges" overnight; 60 minutes kept the 9 real ones.
- **CoinGecko lags the market:** divergence tracks market direction, so the divergence threshold grows with recent moves.

---

## Repository layout

```text
infra/
  bootstrap/            one-time setup notes (IAM grants done by the owner)
  envs/dev/             Terraform: APIs, IAM, Pub/Sub, BigQuery, Workflows,
                        Scheduler, Monitoring, WIF

sql/
  silver/               MERGEs into Silver
  gold/                 candles, anomalies and analytical transformations
  gold/views/           dashboard-serving views, including trading volume
  dq/                   9 data-quality checks (one row per check)
  maintenance/          audited one-off changes

dataflow/               streaming pipeline (Apache Beam)
docker/dq-runner/       DQ runner image
tools/                  run_sql.py, run_dq.py

ingestion/              Coinbase WebSocket and REST publishers

docs/
  adr/                  13 Architecture Decision Records
  runbooks/             operational runbooks
  images/               dashboard export

.github/workflows/      CI and deployment workflows
```

---

## Architecture Decision Records

All major decisions are recorded in [`docs/adr/`](docs/adr/), including:

- [ADR-0008](docs/adr/): SQL ELT with BigQuery MERGE
- [ADR-0009](docs/adr/): Workflows + Scheduler for orchestration instead of Composer
- [ADR-0010](docs/adr/0010-anomaly-detection-rules.md): Explainable anomaly rules and their recalibration
- [ADR-0011](docs/adr/0011-monitoring-and-alerting.md): Monitoring and alerting
- [ADR-0012](docs/adr/0012-dashboard-looker-studio-owner-credentials.md): Dashboard credentials exception
- [ADR-0013](docs/adr/0013-cicd-keyless-github-actions-wif.md): Keyless CI/CD with WIF

---

## Cost

Built to run on a small budget: serverless and scale-to-zero services, Workflows instead of an always-on Composer environment, partitioned and clustered tables, and short streaming sessions that are drained when done.

The batch platform runs for a few hundred rupees over the life of the project; streaming costs roughly $0.10–0.25 per 30-minute session.

---

## Known gaps and next steps

- **Watermark** between streaming and batch, so both can run at once without reading a minute that is still filling.
- A **conformed asset dimension** (`dim_assets`): Coinbase uses `ETH-USD`, CoinGecko `ethereum`.
- A dedicated **operator service account** for streaming sessions, separate from the CI/CD deployer.
- **Notifications** for HIGH anomalies; ML-based detection once weeks of history exist.
- Additional integration tests for SQL transformations and BigQuery schema compatibility.
- Automated validation of the complete dashboard data-source configuration.

---

## Tech stack

**Google Cloud:** Pub/Sub · Dataflow (Apache Beam) · BigQuery · Cloud Storage · Cloud Run (jobs and worker pools) · Workflows · Cloud Scheduler · Cloud Monitoring and Logging · Artifact Registry · IAM and Workload Identity Federation · Looker Studio

**Tooling:** Terraform · Python · SQL · Docker · GitHub Actions · pytest · Ruff