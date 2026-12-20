# cloudflare-ddns

Reconciles one Cloudflare hostname's DNS-only A and AAAA records and optional HTTPS address hints.

## Purpose

The updater creates or patches only the selected records and never deletes
records. Ambiguous matches, invalid addresses, and unsafe HTTPS targets stop
the run before mutation.
HTTPS AliasMode is not managed; ServiceMode retains unrelated parameters and
the other family's hint. Add targets to `CLOUDFLARE_DDNS_HTTPS_ALLOWED_TARGETS`
only after confirming they share the updater's addresses. A lost batch response
is ambiguous: inspect DNS before intervening rather than replaying the POST.

## Getting started

Install Bash, curl, jq, and flock; interface discovery also needs `ip`.
Run `./cloudflare-ddns.sh -h` for flags.
Review the example [service](cloudflare-ddns.service) and
[timer](cloudflare-ddns.timer), set the FQDN and flags, install the executable
at the unit's `ExecStart` path, then enable the timer. Scope the API token to
DNS edit for the intended zone; keep it and the zone ID in the root-owned,
mode-`0400` files named by `LoadCredential=`. Manual operator runs may use
`CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ZONE_ID` instead; set a private writable
`RUNTIME_DIRECTORY` for the lock and temporary credentials.

Enabling the timer or running the updater with a hostname can modify DNS.
Store monitoring URLs as credentials too; do not embed them in configuration.

When `CLOUDFLARE_DDNS_METRICS_FILE` is set, the updater publishes
`cloudflare_ddns_family_last_success_timestamp_seconds{record,family}`
for each successfully validated IPv4 or IPv6 record. An unchanged record can
advance independently of a failed batch for another family. A changed record
advances only after the batch response is confirmed. The aggregate success
timestamp still represents the complete reconciliation, including HTTPS hints.

## Documentation

See the [updater source](cloudflare-ddns.sh) for configuration and
[agent instructions](AGENTS.md) for validation policy. Run offline checks:

```sh
bash -n cloudflare-ddns.sh && bash -n tests/run.sh
shellcheck cloudflare-ddns.sh tests/run.sh
bash tests/run.sh
```

Fixtures use synthetic credentials and mock all HTTP requests.
