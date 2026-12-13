# Cloudflare DDNS

Reconcile one hostname's DNS-only A and AAAA records and, optionally,
the address hints in its HTTPS record. Run `./cloudflare-ddns.sh -h` for flags.
Use `-4` or `-6` where only one family should be managed; `-s` enables HTTPS.

The updater discovers and validates addresses before submitting a single batch
of necessary creates and patches. It never deletes records. Ambiguous matches,
invalid addresses, and unsafe HTTPS targets stop the run before mutation.
HTTPS AliasMode is not managed; ServiceMode retains unrelated parameters and
the other family's hint. Add targets to `CLOUDFLARE_DDNS_HTTPS_ALLOWED_TARGETS`
only after confirming they share the updater's addresses. A lost batch response
is ambiguous: inspect DNS before intervening rather than replaying the POST.

## Install

Install Bash, curl, jq, and flock; interface discovery also needs `ip`.
Review the example [service](cloudflare-ddns.service) and
[timer](cloudflare-ddns.timer), set the FQDN and flags, install the executable
at the unit's `ExecStart` path, then enable the timer. Scope the API token to
DNS edit for the intended zone; keep it and the zone ID in the root-owned,
mode-`0400` files named by `LoadCredential=`. Manual operator runs may use
`CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ZONE_ID` instead; set a private writable
`RUNTIME_DIRECTORY` for the lock and temporary credentials.

Set `CLOUDFLARE_DDNS_A_SOURCE` or `CLOUDFLARE_DDNS_AAAA_SOURCE` to select
`external`, `inet:<iface>`, or `inet6:<iface>[:<token>]` as appropriate.
Optional `A_HC` and `AAAA_HC` URLs are credentials too; use the unit's
credential inputs rather than embedding them in config. To expose metrics,
set `CLOUDFLARE_DDNS_METRICS_FILE` in a writable directory and grant the
scraper read access via `CLOUDFLARE_DDNS_METRICS_MODE`.

## Validate

```sh
bash -n cloudflare-ddns.sh && bash -n tests/run.sh
shellcheck cloudflare-ddns.sh tests/run.sh
bash tests/run.sh
```

Fixtures use synthetic credentials and mock all HTTP requests.
