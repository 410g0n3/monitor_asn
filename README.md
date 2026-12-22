# monitor_asn

A Bash monitor that tracks **announced BGP prefixes** and **RPKI/ROA validation status** for an ASN using the RIPEstat API, sending **Telegram** alerts only when changes are detected.

## Features

- **Prefix change tracking:** detects newly announced (`[+]`) and withdrawn (`[-]`) prefixes compared to the previous run.
- **Stateful RPKI/ROA validation:** checks every announced prefix against `rpki-validation` and notifies only on status changes (`[ALERT]`, `[API_ERROR]`, `[FIXED]`, `[WITHDRAWN]`).
- **Initial baseline alert:** if any announced prefixes already have an invalid ROA or API error on the first run, an initial report is sent.
- **Fault-tolerant:** `curl` timeouts and retries, real Telegram API response verification (`"ok": true`), automatic message truncation below the 4096-character limit, and exit code `1` on failures so `cron`/`systemd` can detect issues.
- **Production-ready:** concurrency locking via `flock`, ASN normalization (accepts `65002` or `AS65002`), and a dedicated state directory.

## Requirements

Make sure the following utilities are installed (the script checks for them on startup):

- `bash`
- `curl`
- `jq`
- `diff`, `cmp`, `sort`, `sed`, `grep`, `awk`
- `flock` (part of `util-linux`)

On Debian/Ubuntu:

```bash
sudo apt update && sudo apt install -y curl jq diffutils util-linux gawk
```

## Installation

1. Copy the script to `/usr/local/bin` with executable permissions:

```bash
sudo install -m 0755 monitor_asn.sh /usr/local/bin/monitor_asn.sh
```

2. Create the configuration and state directories:

```bash
sudo mkdir -p /etc/monitor_asn /var/lib/monitor_asn
```

3. Verify the script syntax:

```bash
bash -n /usr/local/bin/monitor_asn.sh
```

## Configuration

Create `/etc/monitor_asn/env` (or a `.env` file next to the script for local execution):

```bash
sudo nano /etc/monitor_asn/env
```

Content:

```bash
ASN="AS65002"
TELEGRAM_BOT_TOKEN="123456789:ABCdefGHIjklMNOpqrsTUVwxyz"
TELEGRAM_CHAT_ID="-1001234567890"
STATE_DIR="/var/lib/monitor_asn"
```

Set ownership and permissions so only the user running the monitor can read the token and write state files:

```bash
sudo chown -R "$USER":"$USER" /etc/monitor_asn /var/lib/monitor_asn
chmod 600 /etc/monitor_asn/env
```

### Available variables

| Variable | Required | Description | Default |
| --- | --- | --- | --- |
| `ASN` | Yes | ASN number to monitor (with or without the `AS` prefix). | — |
| `TELEGRAM_BOT_TOKEN` | Yes | Bot token obtained from `@BotFather`. | — |
| `TELEGRAM_CHAT_ID` | Yes | Target chat or group ID. | — |
| `STATE_DIR` | No | Writable directory for state files and the lockfile. | `/var/lib/monitor_asn` |
| `ENV_FILE` | No | Path to the environment file. | `.env` next to script, then `/etc/monitor_asn/env` |

## Manual run (initial test)

Run the script once to generate the baseline in `STATE_DIR`:

```bash
/usr/local/bin/monitor_asn.sh
```

On this first run:
- `old_prefixes_<ASN>.txt` and `old_roas_<ASN>.txt` are created.
- If there are already prefixes with an invalid ROA or API error, you will receive an initial Telegram alert.

To simulate the clean `cron` environment before scheduling:

```bash
env -i PATH=/usr/bin:/bin /usr/local/bin/monitor_asn.sh
```

## Hourly automation (`cron`)

Open your user's crontab (`crontab -e`):

```cron
0 * * * * /usr/local/bin/monitor_asn.sh >> /var/lib/monitor_asn/monitor_asn.log 2>&1
```

## Alert reference

### Announced prefixes
- `[+] <prefix>`: newly announced prefix for the ASN.
- `[-] <prefix>`: withdrawn prefix (no longer announced).

### RPKI/ROA status
- `[ALERT] <prefix> (<status>)`: prefix transitioned to `invalid_asn`, `invalid_length`, or `unknown`.
- `[API_ERROR] <prefix>`: RIPEstat did not return a valid response when checking this prefix.
- `[FIXED] <prefix>`: prefix is still announced and its ROA is now `valid`.
- `[WITHDRAWN] <prefix>`: prefix previously had an ROA issue and is no longer announced.

## Exit codes

- `0`: completed successfully (with or without changes).
- `1`: missing dependencies, invalid configuration, RIPEstat API failure, another instance already running (`flock`), or Telegram delivery failure (in which case state files are not updated so the alert is retried on the next run).

## Recomendations
For a more professional tool, check out: https://github.com/nttgin/BGPalerter
