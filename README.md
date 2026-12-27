# Install the panel with Docker

This sets up the whole panel on one Linux server with a single command. The installer puts in Docker, the
panel (API and website), MariaDB, Redis, phpMyAdmin and nginx, and the panel gets its own Let's Encrypt
certificate.

```
internet ──80/443──▶ xmpanel_nginx-proxy ──▶ xmpanel_ui  (the website)
                         │      └──▶ xmpanel_api (the API)
                         └── certificates read from ./storage/app/certs
xmpanel_api ──▶ xmpanel_mariadb (database)     
xmpanel_api ──▶ xmpanel_redis (cache, nodes' online IPs)
```

Every setting is explained in the environment readme. 

## 1. What you need

- A Linux server (Debian, Ubuntu or a Red Hat type) and the **root** user.
- Ports **80 and 443** free and open in the firewall.
- **Two domains** (or sub-domains), both with an A (and AAAA) record pointing to the server:
  - the **website**, for example `www.example.com` (customers open this)
  - the **API**, for example `api.example.com` (the nodes use this)
- A **Cloudflare** account that holds the domains' DNS, and an API token with *Zone, DNS, Edit* for that zone.
  The panel uses it to prove to Let's Encrypt that it owns the domains. It needs no open port and works even
  before DNS points to the server.
- An email address for Let's Encrypt.

## How the pieces fit together

```
 Machine ──runs──▶ Node(s) ──belong to──▶ Node group ◀──chosen by── Plan ──sold as──▶ Order
 (a VPS)          (a protocol              (who may use it)          (what a            │
                   and a port)                                       customer buys)     ▼
   ▲                  │                                                          Subscription
   │ API key          ├── Routing rules (where traffic goes)                       (what the customer
   │ + heartbeat      └── Custom outbounds (extra exits)                            connects with)
```

- A **machine** is a VPS running the node software. It reports its load to the panel and is identified by
  an API key.
- A **node** is one service on a machine: a protocol, a port, a name clients see.
- A **node group** decides which nodes a plan can use. A **plan** points at one group.
- **Routing rules** and **custom outbounds** change where a node sends traffic (block it, send it out through
  another exit).
- A customer buys a **plan** through an **order**, paid by a **payment method**. The result is a
  **subscription**: the link their app connects with.
  
## 2. Install

On the server, as root:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/XMPlusDev/XMPanel/main/install.sh)
```

The installer asks five things:

| Question | Answer |
|---|---|
| Website domain | `www.example.com` |
| API domain | `api.example.com` (a different name from the website) |
| Email for Let's Encrypt | your email |
| Cloudflare API token | the token (typing is hidden) |
| Internal API port | press Enter for `9000` (it is only used inside Docker) |

Then it does everything else:

1. Installs the packages it needs, and Docker if it is missing.
2. Creates `/opt/xmpanel`, writes `.env` (with new random passwords) and the Docker files.
3. Installs the `XMPanel` command (also `xmpanel`).
4. Downloads the images and starts the panel. **The first start asks Let's Encrypt for the certificate. It
   takes a few minutes.** The installer waits up to five minutes for it.
5. Offers to create the first administrator. Answer `y` and follow the questions.

When it finishes it prints the website and API addresses.

Use command below to create an admin account

```
xmpanel admin
```

To install in another folder, set it first: `XMPANEL_DIR=/srv/xmpanel bash install.sh`.

## 3. After the install

1. **Open the ports.** Allow 80 and 443 from everywhere. Redis (6379 and 6380) is for your nodes: allow it
   **only from their IP addresses** (see Redis for panel and nodes readme.
2. **Sign in** at `https://www.example.com` with the administrator you created. If you skipped that step,
   run `xmpanel admin`.
3. **Set the addresses.** In admin general settings: *Panel Frontend URL* is the website domain and
   *Panel Backend URL* is the API domain. Then set the site name, mail and payment methods.
4. **Add your nodes** in Server Management and point them at the **API domain**. Give each node
   the Redis settings .
5. **Crypto payments (optional).** If you take Tron or EVM chain payments, set up the sweep that moves them
   to your cold wallet:. It is configured in `.env` and starts as a dry run.
6. **Back up `/opt/xmpanel/.env`.** It holds the database passwords and the `APP_KEY`, and the data in the
   database cannot be read without the key.

If the installer stops with *no certificate yet*.

## 4. Running it every day

Everything is done with the `xmpanel` command. Run it with no arguments for a menu, or with a word:

| Command | What it does |
|---|---|
| `xmpanel start` / `stop` / `restart` | Start, stop or restart the panel. |
| `xmpanel status` | Show the containers. |
| `xmpanel log` | Follow all logs (Ctrl+C to leave). Also `api`, `ui`, `mariadb`, `redis`, `nginx` for one of them. |
| `xmpanel update` | Back up, pull the newest images and restart  |
| `xmpanel config` | Show `.env` with the secrets hidden (safe to paste into a support message). |
| `xmpanel edit` | Edit `.env`, then restart what changed. |
| `xmpanel admin` | Create an administrator. |
| `xmpanel backup` | Make a backup now. |
| `xmpanel enable` / `disable` | Whether the panel starts again after a server reboot. |
| `xmpanel clean` | Remove old unused images. |
| `xmpanel uninstall` | Remove the containers; it asks before deleting your data. |

Running the installer **again** is safe: it keeps your `.env`, database and uploads and only refreshes the
Docker and nginx files (the old ones are copied to `backups/`).

### Reaching phpMyAdmin

phpMyAdmin is not public. It listens only on the server (`127.0.0.1:8082`). 
From your computer, open a tunnel and then browse to `http://localhost:8082`:
 
#### Using root password
```bash
ssh -L 8082:127.0.0.1:8082 root@<panel-server-ip>
```

#### Using ssh key and key password
```bash
plink -i C:\.ssh\ssh.ppk -L 8082:127.0.0.1:8082 root@<panel-server-ip>
```

Sign in as `root` with `DB_ROOT_PASSWORD` from `.env`.

## 5. Updating and backups

```bash
xmpanel update
```

It backs up first (and stops if the backup fails), pulls the new images, copies the new language files into
`storage/`, restarts, and waits until the panel is healthy. Your database, Redis data and `storage/` are kept.

### Backups

| Folder | Made by | Contains |
|---|---|---|
| `/opt/xmpanel/backups` | `xmpanel backup`, and automatically before each update | database, `.env` and all of `storage` |
| `/opt/xmpanel/storage/app/backups` | the panel's own scheduled database backup | database only |

The first kind is kept **outside `storage`** on purpose: it archives `storage` (it would grow with every
backup), and it contains your `.env`, which the panel itself should not be able to read or delete.

Both folders are on the same server. Copy `/opt/xmpanel/backups` somewhere else from time to time, and keep it
private.

## 6. How the certificate works

With `CERT_ENABLED=true` the panel asks Let's Encrypt for its certificate every time it starts (and reuses a
valid one). It saves it in `storage/app/certs/certificates/<API domain>.crt` and `.key`, and nginx serves both
domains with it. Every day at 23:59 (panel time) the job `check.cert.renew` renews it when 30 days or less
are left. A small container, `xmpanel_certwatch`, notices the new files and restarts nginx for you, so no cron
job is needed.

- The certificate covers the API domain, the website, and the website's `www.` name. The **first** name in
  `CERT_DOMAIN` is the file name and must be the API domain.
- Use `CERT_MODE=dns`. The `http` and `tls` modes need port 80 or 443 inside the API container, which nginx
  holds, so they do not work here.
- Use a Cloudflare token limited to the one zone, and keep it only in `.env`.

### Sellers' and resellers' own domains

A seller or reseller enters a domain and points it at your server with a CNAME. The panel then gets a
certificate for it by itself and nginx serves it. Nothing is done per domain. It needs `ACCOUNT_CERTS=true`,
`CERT_EMAIL`, and port 80 open (Let's Encrypt checks the domain there).

- Every 2 minutes the job `check.cert.accounts` looks at the saved domains. A domain gets its certificate once
  its CNAME points at one of the subscription addresses, so allow a few minutes after setting DNS.
- A domain that fails is tried again 6 hours later (restart `xmpanel_api` to retry at once). Failures are in
  the API log as `account certificates: ...`.
- Removing a domain deletes its certificate. Files are in `storage/app/certs/domains/`.
- A domain behind another proxy (for example Cloudflare's orange cloud) may fail the check: use a plain DNS
  record.
- These domains serve **subscriptions only**. Web pages and sign-in answer `404` there. See Domain binding.

## 7. Troubleshooting

| Symptom | Check |
|---|---|
| *no certificate yet* after the install | `docker compose logs xmpanel_api` in `/opt/xmpanel`. Usually a wrong Cloudflare token, a domain whose zone is not in that Cloudflare account, or a wrong email. Fix `.env` with `xmpanel edit`, then `xmpanel restart`. |
| Let's Encrypt rate limit | Failed attempts repeat quickly. Fix the cause first, then wait; an hour for failed validations. |
| `nginx-proxy` restarts in a loop | `xmpanel nginx`: usually the certificate does not exist yet (see the API log), or `API_HOST`, `UI_HOST` or `APP_PORT` is missing in `.env`. |
| Browser shows the old certificate after renewal | The `xmpanel_certwatch` container restarts nginx within about 10 minutes. Or run `docker restart xmpanel_nginx-proxy`. |
| API restarts in a loop | `xmpanel api`: usually a wrong `DB_HOST` or database password. Compose waits for MariaDB and Redis to be healthy. |
| Website cannot reach the API | `API_URL` in `/opt/xmpanel/ecosystem.config.cjs` must be `http://xmpanel_api:<APP_PORT>`. |
| Redis `OOM` or an odd memory limit | `REDIS_MAX_MEMORY` written without `mb`. |
| Health check fails | `docker exec xmpanel_api curl -f http://127.0.0.1:9000/api/health` (use your `APP_PORT`). |
| Live updates do not work | `REVERB_HOST` must be the API domain, `REVERB_PORT=443`, `REVERB_SCHEME=https`. |
| The panel counts no online IPs | See Redis for panel and nodes |
