# MVP “Дача Online” — Technical Specification

**Goal:** build a reusable demo/product for remote monitoring of a country house/boiler room without a static white IP: ZONT/cameras/mini PC/server health → Prometheus/Grafana → Telegram alerts and reports.

**Primary outcome:** working showcase on Леонид's own setup that can be sold as an installation package to first customers.

**Architecture:** the customer's site stays behind NAT. The mini PC initiates outbound connections and exposes only controlled metrics/recording/health checks. VPS hosts public-facing relay, Grafana/Prometheus/Alertmanager and Telegram notification path. No raw public SSH to home devices by default.

**Tech stack:** Ubuntu/Linux mini PC, VPS, WireGuard or existing secure reverse proxy, Prometheus, Grafana, Alertmanager, Python exporters, systemd, Telegram bot, optional camera RTSP/NAS recording.

---

## 1. Product scope

### 1.1 What the MVP monitors

Required:
- mini PC availability;
- VPS availability;
- internet connectivity from the country house;
- disk, CPU, RAM on mini PC;
- Prometheus scrape health;
- ZONT device availability if API access is available;
- ZONT temperature metrics if API access is available;
- Telegram alerts for critical conditions.

Optional in MVP, but planned:
- boiler state/errors from ZONT if the API exposes them;
- camera availability via RTSP/ping/vendor API;
- camera recording freshness: “there are new files in the archive”; 
- electricity/power status if available from ZONT/UPS/smart plug;
- daily/weekly Telegram summary.

### 1.2 What is explicitly out of scope for MVP

- Full smart-home control automation.
- Public unrestricted remote shell.
- Multi-tenant SaaS panel.
- Payment integration.
- Automatic repair actions that can affect heating/electricity.
- Camera cloud hacking if no legal/local stream is available.

---

## 2. User-facing packages

### 2.1 Demo package: “Дача Online Basic”

Customer-visible promise:
- “You get a dashboard and Telegram alerts if the house, internet, boiler monitor, or camera goes offline.”

Includes:
- one dashboard;
- 5–8 key alerts;
- Telegram alert channel;
- one installation guide;
- one support checklist.

### 2.2 Future paid tiers

Basic:
- availability;
- temperature;
- Telegram alerts;
- Grafana dashboard.

Standard:
- Basic + camera health/archive checks;
- weekly reports;
- mini PC/VPS maintenance.

Pro:
- Standard + multiple houses/devices;
- custom integrations;
- SLA-style monitoring.

---

## 3. High-level architecture

```text
Country house / customer site

ZONT device/API ─┐
Camera/RTSP  ───┼── mini PC ── outbound secure tunnel/VPN ── VPS
Router/Internet ┘       │                                  │
                        │                                  ├─ Prometheus
                        ├─ exporters                       ├─ Grafana
                        ├─ recording checks                ├─ Alertmanager
                        └─ systemd services                └─ Telegram bot
```

### 3.1 Mini PC responsibilities

- Run local exporters/check scripts.
- Pull/read local device data where possible.
- Check camera/archive freshness.
- Send metrics to VPS or expose them over secure tunnel.
- Avoid accepting public inbound connections.

### 3.2 VPS responsibilities

- Host Prometheus, Grafana, Alertmanager.
- Store metrics and dashboards.
- Deliver Telegram alerts.
- Optionally host secure relay for controlled remote diagnostics.

---

## 4. Security requirements

### 4.1 Access model

- No password SSH to mini PC.
- Key-based SSH only where SSH is required.
- Prefer outbound tunnel/VPN from mini PC to VPS.
- Do not rely on static source-IP allowlists because home public IP is dynamic.
- Use narrow allowlisted maintenance commands for agent-based remote execution.

### 4.2 Secrets

Secrets must not be committed into repositories or included in public bundles:
- Telegram bot token;
- ZONT API token/login/password;
- private SSH keys;
- TLS CA private key;
- camera credentials;
- Grafana admin password.

Recommended storage:
- `/etc/dacha-online/*.env` with `0600 root:root`;
- systemd `EnvironmentFile=`;
- `.env.example` with placeholders only.

### 4.3 Telegram alerts safety

Telegram messages must not include:
- passwords;
- full tokens;
- private IP ranges unless needed;
- exact customer address.

---

## 5. Data sources

### 5.1 System metrics

Source:
- node_exporter on mini PC and VPS.

Metrics:
- host up/down;
- CPU load;
- memory usage;
- disk free;
- filesystem errors if available;
- network connectivity.

### 5.2 ZONT metrics

Source options, in priority order:
1. Official ZONT API if available.
2. Export from ZONT web account if API is accessible.
3. Email/notification parsing only as fallback.

Required metrics:
- `zont_device_online` — 1/0;
- `zont_temperature_celsius{sensor="..."}`;
- `zont_last_update_timestamp_seconds`.

Optional metrics:
- `zont_boiler_state`;
- `zont_boiler_error`;
- `zont_power_state`;
- `zont_target_temperature_celsius`.

### 5.3 Camera metrics

Source options:
1. RTSP stream check.
2. Local NAS/archive directory freshness.
3. Camera HTTP endpoint if available.
4. Vendor cloud status only if no local option exists.

Required metrics:
- `camera_online{camera="..."}` — 1/0;
- `camera_archive_latest_file_timestamp_seconds`;
- `camera_archive_free_bytes`.

---

## 6. Exporters and services

### 6.1 `zont-exporter`

Purpose:
- query ZONT periodically;
- expose Prometheus metrics on localhost or tunnel-accessible port.

Config:
- `/etc/dacha-online/zont.env`:
  - `ZONT_LOGIN=` or `ZONT_TOKEN=`;
  - `ZONT_PASSWORD=` if needed;
  - `ZONT_DEVICE_ID=`;
  - `EXPORTER_PORT=9811`.

Systemd service:
- `dacha-zont-exporter.service`.

Acceptance criteria:
- `curl http://127.0.0.1:9811/metrics` returns Prometheus text format;
- wrong credentials produce metric `zont_scrape_success 0`, not a crash loop;
- logs do not print secrets.

### 6.2 `camera-health-exporter`

Purpose:
- check camera stream/archive health;
- expose Prometheus metrics.

Config:
- `/etc/dacha-online/camera.env`:
  - `CAMERA_NAME=`;
  - `CAMERA_RTSP_URL=` optional;
  - `ARCHIVE_PATH=` optional;
  - `MAX_ARCHIVE_AGE_SECONDS=7200`;
  - `EXPORTER_PORT=9812`.

Acceptance criteria:
- RTSP unavailable sets `camera_online 0`;
- no new archive files for threshold sets stale metric;
- service stays alive after transient camera failure.

### 6.3 `site-health-exporter`

Purpose:
- check internet, DNS, tunnel, and key endpoints.

Metrics:
- `site_internet_up`;
- `site_dns_up`;
- `site_vps_reachable`;
- `site_last_success_timestamp_seconds`.

---

## 7. Prometheus configuration

### 7.1 Scrape targets

Required jobs:
- `node-mini-pc`;
- `node-vps`;
- `zont-exporter`;
- `camera-health-exporter`;
- `site-health-exporter`.

Example target model:

```yaml
scrape_configs:
  - job_name: node-mini-pc
    static_configs:
      - targets: ["mini-pc-tunnel:9100"]

  - job_name: zont-exporter
    static_configs:
      - targets: ["mini-pc-tunnel:9811"]

  - job_name: camera-health-exporter
    static_configs:
      - targets: ["mini-pc-tunnel:9812"]
```

### 7.2 Retention

MVP retention:
- 30 days minimum;
- 90 days preferred if disk allows.

---

## 8. Alerting requirements

### 8.1 Critical alerts

Must send to Telegram immediately:
- mini PC offline for 5 minutes;
- ZONT offline or no data for 10 minutes;
- temperature below configured critical threshold;
- camera/archive stale for configured threshold;
- VPS disk free below 15%;
- Prometheus target down.

### 8.2 Warning alerts

Can be grouped/delayed:
- high CPU/load for 30 minutes;
- disk free below 25%;
- camera intermittent failures;
- missing weekly backup/archive check.

### 8.3 Telegram message format

Example:

```text
🚨 Дача Online: critical alert
Object: Demo house
Problem: Temperature below threshold
Sensor: living_room
Current: 3.8°C
Threshold: 5.0°C
Since: 12 min
Dashboard: https://...
```

---

## 9. Grafana dashboard requirements

Dashboard title:
- `Дача Online — Overview`

Panels:
1. Site status: online/offline.
2. Current temperatures.
3. Temperature over 24h.
4. ZONT last update age.
5. Camera online/archive freshness.
6. Mini PC CPU/RAM/disk.
7. Internet/tunnel status.
8. Alert history or current active alerts.

Visual requirements:
- green/yellow/red status blocks;
- mobile-readable layout;
- no secrets in panel titles/queries;
- demo screenshot suitable for sales page.

---

## 10. Installation layout

### 10.1 Mini PC paths

```text
/opt/dacha-online/
  exporters/
  scripts/
  README.md

/etc/dacha-online/
  zont.env
  camera.env
  site.env

/var/lib/dacha-online/
  state/

/var/log/dacha-online/
  *.log
```

### 10.2 VPS paths

```text
/opt/dacha-online-monitoring/
  prometheus/
  alertmanager/
  grafana/
  dashboards/
  provisioning/

/etc/dacha-online-monitoring/
  telegram.env
  prometheus.yml
  alertmanager.yml
```

---

## 11. Acceptance criteria for MVP

MVP is complete when:

- mini PC metrics are visible in Grafana;
- VPS metrics are visible in Grafana;
- at least one ZONT or mock ZONT metric is visible;
- at least one camera/archive health metric is visible or explicitly marked unavailable;
- Telegram receives a test alert;
- Prometheus shows all configured targets;
- dashboard has a clean screenshot for sales/demo;
- setup steps are documented well enough to repeat for a first customer;
- secrets are stored outside git and not printed in logs.

---

## 12. Implementation plan

### Phase 0 — Discovery

Objective: collect exact current environment details before coding.

Tasks:
1. Identify mini PC OS/version.
2. Identify current tunnel/VPN/reverse proxy state.
3. Identify Prometheus/Grafana location.
4. Confirm ZONT API access method.
5. Confirm camera model, RTSP availability, NAS/archive path.
6. Confirm Telegram bot/channel for alerts.

Deliverable:
- `docs/discovery.md` with real values and unknowns.

### Phase 1 — Baseline monitoring

Objective: get mini PC and VPS visible in Grafana.

Tasks:
1. Install/verify node_exporter on mini PC.
2. Install/verify node_exporter on VPS.
3. Add Prometheus scrape jobs.
4. Add basic Grafana dashboard panels.
5. Add alert for target down.

Deliverable:
- working host monitoring dashboard.

### Phase 2 — Telegram alerting

Objective: deliver real alerts to Telegram.

Tasks:
1. Create/verify Telegram bot token.
2. Configure Alertmanager Telegram receiver.
3. Send test alert.
4. Add alert templates.
5. Verify resolved notifications.

Deliverable:
- test alert and resolved alert received in Telegram.

### Phase 3 — ZONT exporter

Objective: ingest heating/temperature data.

Tasks:
1. Research/confirm ZONT API endpoint and auth.
2. Build minimal Python exporter.
3. Add env config and systemd service.
4. Add Prometheus scrape job.
5. Add Grafana panels.
6. Add critical temperature and stale-data alerts.

Deliverable:
- live ZONT temperature/status in Grafana.

### Phase 4 — Camera/archive health

Objective: know if camera or recording is broken.

Tasks:
1. Confirm RTSP or archive source.
2. Build camera health check script/exporter.
3. Add systemd service.
4. Add Prometheus scrape job.
5. Add Grafana panels.
6. Add stale archive/camera offline alert.

Deliverable:
- camera/archive health in Grafana + Telegram alert.

### Phase 5 — Product packaging

Objective: turn the setup into a repeatable service.

Tasks:
1. Create customer checklist.
2. Create install checklist.
3. Create troubleshooting checklist.
4. Export sanitized Grafana dashboard JSON.
5. Create demo screenshots.
6. Draft sales text and pricing.

Deliverable:
- reusable `Dacha Online` installation pack.

---

## 13. Customer onboarding checklist

Ask customer:
- Is there stable internet at the house?
- Is there ZONT? Which model/account access?
- Are there cameras? Which model?
- Is RTSP/NAS/local recording available?
- Is there a mini PC/router/server onsite?
- Do they have a VPS/domain, or should we provide one?
- Who receives Telegram alerts?
- Critical temperature threshold?
- What should happen if alert fires?

---

## 14. Risks and mitigations

Risk: ZONT API access unavailable.
- Mitigation: start with manual/mock metric and document API dependency.

Risk: Xiaomi/camera has no local RTSP.
- Mitigation: monitor archive folder or device network availability first; do not promise video archive until confirmed.

Risk: dynamic public IP breaks access.
- Mitigation: use outbound tunnel/VPN and key-based auth; avoid static IP allowlists.

Risk: false alerts annoy customer.
- Mitigation: use sensible `for:` durations and grouped notifications.

Risk: secrets leak in logs/backups.
- Mitigation: env files with restricted permissions; sanitize logs and screenshots.

---

## 15. First implementation commands to run next

These are discovery-only and safe:

```bash
uname -a
lsb_release -a || cat /etc/os-release
systemctl status prometheus grafana-server alertmanager --no-pager
ss -ltnp
```

On mini PC, additionally:

```bash
systemctl status node_exporter --no-pager
ip addr
ip route
find / -maxdepth 3 -iname '*camera*' -o -iname '*zont*' 2>/dev/null | head -50
```

---

## 16. Definition of done

The MVP can be shown to customers when Леонид can open one Grafana dashboard and demonstrate:

- “house online/offline”;
- current temperature;
- 24h temperature chart;
- camera/archive health or a clearly stated placeholder;
- mini PC health;
- Telegram critical alert test;
- short written installation offer with price.
