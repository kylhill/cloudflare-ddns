#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT_DIR/cloudflare-ddns.sh"
TEST_TMP=$(mktemp -d)
MOCKBIN="$TEST_TMP/bin"
CURL_LOG="$TEST_TMP/curl.log"
IP_LOG="$TEST_TMP/ip.log"
SENDMAIL_LOG="$TEST_TMP/sendmail.log"

cleanup() {
    rm -rf "$TEST_TMP"
}
trap cleanup EXIT

mkdir -p "$MOCKBIN"

cat >"$MOCKBIN/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

method=GET
family=""
source_ip=""
data=""
type=""
name_exact=""
url=""
config_file=""
output_file=""

raw=""
for arg in "$@"; do
    raw+="${raw:+ }$arg"
done

while (($#)); do
    case "$1" in
        -X)
            method="$2"
            shift 2
            ;;
        --data-binary)
            data="$2"
            shift 2
            ;;
        --data-urlencode)
            case "$2" in
                type=*) type="${2#type=}" ;;
                name.exact=*) name_exact="${2#name.exact=}" ;;
            esac
            shift 2
            ;;
        --config)
            config_file="$2"
            shift 2
            ;;
        -o|--output)
            output_file="$2"
            shift 2
            ;;
        -4|-6)
            family="$1"
            shift
            ;;
        --interface)
            source_ip="${2#host!}"
            shift 2
            ;;
        http://*|https://*)
            url="$1"
            shift
            ;;
        *)
            shift
            ;;
    esac
done

[[ -n "$output_file" ]] && exec >"$output_file"

config_mode=""
if [[ "$config_file" == - ]]; then
    IFS= read -r config_line
    url="${config_line#url = \"}"
    url="${url%\"}"
elif [[ -n "$config_file" ]]; then
    config_mode=$(stat -c '%a' "$config_file")
fi
printf 'method=%s family=%s type=%s name_exact=%s url=%s data=%s config=%s mode=%s raw=%s\n' \
    "$method" "$family" "$type" "$name_exact" "$url" "$data" "$config_file" "$config_mode" "$raw" >>"$TEST_CURL_LOG"

json_record() {
    local id="$1" content="$2" proxied="$3" ttl="$4"
    jq -nc --arg id "$id" --arg content "$content" --argjson proxied "$proxied" --argjson ttl "$ttl" \
        '{id:$id, content:$content, proxied:$proxied, ttl:$ttl}'
}

json_https_record() {
    local id="$1" value="$2" ttl="$3"
    jq -nc --arg id "$id" --arg value "$value" --argjson ttl "$ttl" \
        '{id:$id, type:"HTTPS", ttl:$ttl, data:{priority:1, target:".", value:$value}}'
}

records_response() {
    local total="$1" result="$2" pages="${3:-1}"
    jq -nc --argjson result "$result" --argjson total "$total" --argjson pages "$pages" \
        '{success:true, errors:[], result:$result, result_info:{count:($result | length), total_count:$total, total_pages:$pages}}'
}

if [[ "$url" == *cdn-cgi/trace ]]; then
    if [[ -n "$source_ip" ]]; then
        if [[ "${TEST_SCENARIO:-}" == ipv4_mismatch ]]; then
            printf 'ip=1.1.1.1\n'
            exit 0
        fi
        if [[ "${TEST_SCENARIO:-}" == ipv6_fallback_equivalent && "$source_ip" == *::42 ]]; then
            printf 'ip=2606:4700:4700::99\n'
            exit 0
        fi
        printf 'ip=%s\n' "$source_ip"
        exit 0
    fi
    if [[ "${TEST_SCENARIO:-}" == private_provider ]]; then
        [[ "$family" == -4 ]] && printf 'ip=10.0.0.1\n' || printf 'ip=fd00::1\n'
        exit 0
    fi
    if [[ "${TEST_SCENARIO:-}" == invalid_provider_fallback ]]; then
        case "$family" in
            -4) printf '<html>not an ip</html>\n' ;;
            -6) printf ':::\n' ;;
            *) exit 7 ;;
        esac
        exit 0
    fi
    if [[ "${TEST_SCENARIO:-}" == ipv6_bad_trailing || "${TEST_SCENARIO:-}" == ipv6_bad_full_trailing ]]; then
        [[ "$TEST_SCENARIO" == ipv6_bad_trailing ]] && printf 'ip=2606:4700:4700::42:\n' || printf 'ip=2606:4700:4700:0:0:0:0:42:\n'
        exit 0
    fi
    case "$family" in
        -4) printf 'ip=8.8.8.42\n' ;;
        -6) printf 'ip=2606:4700:4700::42\n' ;;
        *) exit 7 ;;
    esac
    exit 0
fi

if [[ "$url" == *icanhazip.com ]]; then
    if [[ "${TEST_SCENARIO:-}" == private_provider ]]; then
        [[ "$family" == -4 ]] && printf '127.0.0.1\n' || printf 'fe80::1\n'
        exit 0
    fi
    case "$family" in
        -4) printf '8.8.8.43\n' ;;
        -6) printf '2606:4700:4700::43\n' ;;
        *) exit 7 ;;
    esac
    exit 0
fi

if [[ "$url" == *ifconfig.co ]]; then
    if [[ "${TEST_SCENARIO:-}" == private_provider ]]; then
        [[ "$family" == -4 ]] && printf '192.168.1.1\n' || printf '::1\n'
        exit 0
    fi
fi

if [[ "$url" == http://hc.example/* ]]; then
    [[ "${TEST_SCENARIO:-}" == no_change_hc_fail ]] && exit 7
    printf 'ok\n'
    exit 0
fi

if [[ "$method" == GET && "$url" == */dns_records ]]; then
    case "${TEST_SCENARIO:-}" in
        create_a)
            records_response 0 '[]'
            ;;
        signal_exit)
            kill -s "$TEST_SIGNAL" "$TEST_SCRIPT_PID"
            exit 1
            ;;
        get_failure)
            printf '{"success":false,"errors":[{"code":9109,"message":"bad token fixture"}]}\n'
            exit 22
            ;;
        api_envelope_failure)
            printf '{"success":false,"errors":[{"code":1000,"message":"HTTP 200 failure fixture"}]}\n'
            ;;
        malformed_api)
            printf '{not-json\n'
            ;;
        missing_result)
            printf '{"success":true,"errors":[],"result_info":{"total_pages":1}}\n'
            ;;
        string_success)
            printf '{"success":"true","errors":[],"result":[],"result_info":{"total_pages":1}}\n'
            ;;
        retry_then_success)
            if [[ -n "$output_file" ]]; then
                records_response 1 "[$(json_record A1 8.8.8.42 false 3600)]"
            else
                printf '{"temporary":"failure body"}\n'
                records_response 1 "[$(json_record A1 8.8.8.42 false 3600)]"
            fi
            ;;
        private_provider)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.42 false 3600)]"
            else
                records_response 1 "[$(json_record AAAA1 2606:4700:4700::42 false 3600)]"
            fi
            ;;
        duplicate)
            records_response 2 "[$(json_record A1 8.8.8.42 false 3600),$(json_record A2 8.8.8.43 false 3600)]"
            ;;
        multi_page)
            records_response 100 "[$(json_record A1 8.8.8.42 false 3600)]" 2
            ;;
        broad_total_count)
            records_response 100 "[$(json_record A1 8.8.8.42 false 3600)]"
            ;;
        ttl60)
            records_response 1 "[$(json_record A1 8.8.8.42 true 120)]"
            ;;
        proxied_only)
            records_response 1 "[$(json_record A1 8.8.8.42 true 3600)]"
            ;;
        lowercase)
            records_response 1 "[$(json_record A1 8.8.8.42 false 3600)]"
            ;;
        ipv6_iface|ipv6_deprecated_published|ipv6_interface_prefix)
            records_response 1 "[$(json_record AAAA1 2606:4700:4700::42 false 3600)]"
            ;;
        ipv6_equivalent)
            records_response 1 "[$(json_record AAAA1 2606:4700:4700:0:0:0:0:42 false 3600)]"
            ;;
        ipv6_tie|ipv6_longest)
            records_response 1 "[$(json_record AAAA1 2606:4700:4700::99 false 3600)]"
            ;;
        ipv6_published)
            records_response 1 "[$(json_record AAAA1 2606:4700:4700::42 false 3600)]"
            ;;
        ipv6_fallback_equivalent)
            records_response 1 "[$(json_record AAAA1 2606:4700:4700:0:0:0:0:42 false 3600)]"
            ;;
        ipv4_iface|ipv4_mismatch|ipv4_ambiguous)
            records_response 1 "[$(json_record A1 8.8.4.4 false 3600)]"
            ;;
        invalid_provider_fallback|ipv6_bad_trailing|ipv6_bad_full_trailing)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.43 false 3600)]"
            elif [[ "$type" == AAAA ]]; then
                records_response 1 "[$(json_record AAAA1 2606:4700:4700::43 false 3600)]"
            else
                records_response 0 '[]'
            fi
            ;;
        https_empty|https_create|https_alias)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.1 false 3600)]"
            elif [[ "$TEST_SCENARIO" == https_create ]]; then
                records_response 0 '[]'
            elif [[ "$TEST_SCENARIO" == https_alias ]]; then
                jq -nc '{success:true,errors:[],result:[{id:"H1",ttl:3600,data:{priority:0,target:"svc.example.com",value:""}}],result_info:{total_pages:1}}'
            else
                records_response 1 "[$(json_https_record H1 '' 3600)]"
            fi
            ;;
        https_preserve|https_target)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.1 false 3600)]"
            elif [[ "$type" == HTTPS ]]; then
                jq -nc --arg target "$TEST_HTTPS_TARGET" --arg value 'alpn="h3,h2" port="8443" ech="abc" ipv4hint=8.8.8.1 ipv6hint=2606:4700:4700::1' \
                    '{success:true, errors:[], result:[{id:"H1", type:"HTTPS", ttl:3600, data:{priority:2, target:$target, value:$value}}], result_info:{count:1, total_count:1, total_pages:1}}'
            else
                records_response 0 '[]'
            fi
            ;;
        https_preserve_v6)
            if [[ "$type" == AAAA ]]; then
                records_response 1 "[$(json_record AAAA1 2606:4700:4700::1 false 3600)]"
            elif [[ "$type" == HTTPS ]]; then
                jq -nc --arg value 'alpn="h3,h2" port="8443" ipv4hint=8.8.8.9 ipv6hint=2606:4700:4700::1' \
                    '{success:true, errors:[], result:[{id:"H1", type:"HTTPS", ttl:3600, data:{priority:3, target:"svc6.example.com", value:$value}}], result_info:{count:1, total_count:1, total_pages:1}}'
            else
                records_response 0 '[]'
            fi
            ;;
        https_ttl_only|https_inactive_hint_list)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.42 false 3600)]"
            elif [[ "$TEST_SCENARIO" == https_inactive_hint_list ]]; then
                records_response 1 "[$(json_https_record H1 'alpn="h3,h2" ipv4hint=8.8.8.42 ipv6hint=2606:4700:4700::1,2606:4700:4700::2' 3600)]"
            else
                records_response 1 "[$(json_https_record H1 'alpn="h3,h2" ipv4hint=8.8.8.42 ipv6hint=2606:4700:4700::1' 120)]"
            fi
            ;;
        https_escape)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.1 false 3600)]"
            else
                records_response 1 "[$(json_https_record H1 'alpn="h3,h2" key654="a\\b" ipv4hint=8.8.8.1' 3600)]"
            fi
            ;;
        batch_all|batch_failure|batch_timeout|batch_count_mismatch|batch_success_errors|batch_missing_errors|batch_wrong_patch|batch_multiple_envelopes)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.1 false 3600)]"
            elif [[ "$type" == AAAA ]]; then
                records_response 1 "[$(json_record AAAA1 2606:4700:4700::1 false 3600)]"
            else
                records_response 1 "[$(json_https_record H1 'alpn="h3,h2" ipv4hint=8.8.8.1 ipv6hint=2606:4700:4700::1' 3600)]"
            fi
            ;;
        only_aaaa)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.42 false 3600)]"
            elif [[ "$type" == AAAA ]]; then
                records_response 1 "[$(json_record AAAA1 2606:4700:4700::1 false 3600)]"
            else
                records_response 1 "[$(json_https_record H1 'alpn="h3,h2" ipv4hint=8.8.8.42 ipv6hint=2606:4700:4700::42' 3600)]"
            fi
            ;;
        no_change|no_change_hc_fail)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.42 false 3600)]"
            elif [[ "$type" == AAAA ]]; then
                records_response 1 "[$(json_record AAAA1 2606:4700:4700::42 false 3600)]"
            else
                records_response 1 "[$(json_https_record H1 'alpn="h3,h2" ipv4hint=8.8.8.42 ipv6hint=2606:4700:4700::42' 3600)]"
            fi
            ;;
        mixed_create_update|batch_wrong_create|batch_duplicate_ids)
            if [[ "$type" == A || "$type" == HTTPS ]]; then
                records_response 0 '[]'
            else
                records_response 1 "[$(json_record AAAA1 2606:4700:4700::1 false 3600)]"
            fi
            ;;
        duplicate_https)
            if [[ "$type" == A ]]; then
                records_response 1 "[$(json_record A1 8.8.8.42 false 3600)]"
            else
                records_response 2 "[$(json_https_record H1 'alpn="h3"' 3600),$(json_https_record H2 'alpn="h2"' 3600)]"
            fi
            ;;
        *)
            printf 'unknown TEST_SCENARIO: %s\n' "${TEST_SCENARIO:-}" >&2
            exit 64
            ;;
    esac
    exit 0
fi

if [[ "$method" == POST && "$url" == */dns_records/batch ]]; then
    if [[ "${TEST_SCENARIO:-}" == batch_timeout ]]; then
        exit 28
    fi
    if [[ "${TEST_SCENARIO:-}" == batch_failure ]]; then
        printf '{"success":false,"errors":[{"code":1004,"message":"invalid HTTPS fixture"}]}\n'
        exit 0
    fi
    if [[ "${TEST_SCENARIO:-}" == batch_count_mismatch ]]; then
        printf '{"success":true,"errors":[],"result":{"patches":[],"posts":[]}}\n'
        exit 0
    fi
    if [[ "${TEST_SCENARIO:-}" == batch_success_errors ]]; then
        jq -nc --argjson request "$data" \
            '{success:true,errors:[{code:1001,message:"operation warning fixture"}],result:{patches:[$request.patches[]? | {id:.id}],posts:[$request.posts[]? | {id:"created"}]}}'
        exit 0
    fi
    if [[ "${TEST_SCENARIO:-}" == batch_missing_errors ]]; then
        jq -nc --argjson request "$data" \
            '{success:true,result:{patches:[$request.patches[]? | {id:.id}],posts:[$request.posts[]? | {id:"created"}]}}'
        exit 0
    fi
    response=$(jq -nc --argjson request "$data" '
        {success:true,errors:[],result:{
            patches:([$request.patches[]? | {id}] | reverse),
            posts:([$request.posts[]? | {id:("created-" + .type), type, name:(.name | ascii_upcase | . + ".")}] | reverse)
        }}')
    case "$TEST_SCENARIO" in
        batch_wrong_patch) jq '.result.patches[0].id = "unexpected"' <<<"$response" ;;
        batch_wrong_create) jq '.result.posts[0].type = "AAAA"' <<<"$response" ;;
        batch_duplicate_ids) jq '.result.posts[0].id = .result.patches[0].id' <<<"$response" ;;
        batch_multiple_envelopes)
            jq '.success = false' <<<"$response"
            printf '%s\n' "$response"
            ;;
        *) printf '%s\n' "$response" ;;
    esac
    exit 0
fi

printf 'unhandled curl fixture: %s\n' "$raw" >&2
exit 65
EOF

cat >"$MOCKBIN/ip" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$TEST_IP_LOG"
if [[ "${TEST_SCENARIO:-}" == ipv4_ambiguous ]]; then
    printf '[{"addr_info":[{"family":"inet","local":"8.8.4.4","scope":"global"},{"family":"inet","local":"1.1.1.1","scope":"global"}]}]\n'
elif [[ "$*" == *" -4 "* || "$1" == "-j" && "$2" == "-4" ]]; then
    printf '[{"addr_info":[{"family":"inet","local":"8.8.4.4","scope":"global"},{"family":"inet","local":"1.1.1.1","scope":"global","deprecated":true},{"family":"inet","local":"1.0.0.1","scope":"global","tentative":true},{"family":"inet","local":"8.8.8.8","scope":"global","dadfailed":true},{"family":"inet","local":"9.9.9.9","scope":"global","preferred_life_time":0}]}]\n'
elif [[ "${TEST_SCENARIO:-}" == ipv6_interface_prefix ]]; then
    printf '[{"ifname":"ens3","addr_info":[{"family":"inet6","local":"2606:4700:4700::43","scope":"global","preferred_life_time":1800}]},{"ifname":"wg0","addr_info":[{"family":"inet6","local":"2606:4700:4700::42","scope":"global","preferred_life_time":3600}]}]\n'
elif [[ "${TEST_SCENARIO:-}" == ipv6_deprecated_published ]]; then
    printf '[{"addr_info":[{"family":"inet6","local":"2606:4700:4700::42","scope":"global","deprecated":true,"preferred_life_time":0},{"family":"inet6","local":"2606:4700:4700::43","scope":"global","preferred_life_time":1800}]}]\n'
elif [[ "${TEST_SCENARIO:-}" == ipv6_tie ]]; then
    printf '[{"addr_info":[{"family":"inet6","local":"2606:4700:4700::42","scope":"global","preferred_life_time":1800},{"family":"inet6","local":"2606:4700:4700::43","scope":"global","preferred_life_time":1800}]}]\n'
elif [[ "${TEST_SCENARIO:-}" == ipv6_longest || "${TEST_SCENARIO:-}" == ipv6_published ||
        "${TEST_SCENARIO:-}" == ipv6_fallback_equivalent ]]; then
    printf '[{"addr_info":[{"family":"inet6","local":"2606:4700:4700::42","scope":"global","preferred_life_time":1800},{"family":"inet6","local":"2606:4700:4700::43","scope":"global","preferred_life_time":3600}]}]\n'
else
    printf '[{"addr_info":[{"family":"inet6","local":"2606:4700:4700::dead","scope":"global","temporary":true,"preferred_life_time":3600},{"family":"inet6","local":"2606:4700:4700::bad","scope":"global","deprecated":true,"preferred_life_time":7200},{"family":"inet6","local":"2606:4700:4700::dad","scope":"global","dadfailed":true,"preferred_life_time":7200},{"family":"inet6","local":"2606:4700:4700::dad2","scope":"global","tentative":true,"preferred_life_time":7200},{"family":"inet6","local":"2606:4700:4700::0","scope":"global","preferred_life_time":0},{"family":"inet6","local":"2606:4700:4700::42","scope":"global","preferred_life_time":1800}]}]\n'
fi
EOF

cat >"$MOCKBIN/sendmail" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cat >>"$TEST_SENDMAIL_LOG"
EOF

cat >"$MOCKBIN/flock" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${TEST_SCENARIO:-}" == lock_held ]] && exit 1
exec /usr/bin/flock "$@"
EOF

chmod +x "$MOCKBIN/curl" "$MOCKBIN/ip" "$MOCKBIN/sendmail" "$MOCKBIN/flock"

fail() {
    printf 'not ok - %s\n' "$1" >&2
    exit 1
}

assert_contains() {
    local file="$1" needle="$2"
    grep -F -- "$needle" "$file" >/dev/null || fail "expected '$needle' in $file"
}

assert_not_contains() {
    local file="$1" needle="$2"
    if grep -F -- "$needle" "$file" >/dev/null; then
        fail "did not expect '$needle' in $file"
    fi
}

reset_logs() {
    : >"$CURL_LOG"
    : >"$IP_LOG"
    : >"$SENDMAIL_LOG"
}

run_script() {
    local scenario="$1" output="$2"
    shift 2
    local runtime_dir="$TEST_TMP/runtime-$scenario"
    local ipv6_iface="" ipv4_iface=""
    local a_hc="${RUN_A_HC:-}" aaaa_hc="${RUN_AAAA_HC:-}"
    local zone_id="${RUN_ZONE_ID:-0123456789abcdef0123456789abcdef}"
    local api_token="${RUN_API_TOKEN:-test-token}"
    mkdir -p "$runtime_dir"
    [[ "$scenario" == ipv6_iface || "$scenario" == ipv6_deprecated_published || "$scenario" == ipv6_tie || "$scenario" == ipv6_longest ||
       "$scenario" == ipv6_published || "$scenario" == ipv6_fallback_equivalent ]] && ipv6_iface="eth0"
    [[ "$scenario" == ipv4_iface || "$scenario" == ipv4_mismatch || "$scenario" == ipv4_ambiguous ]] && ipv4_iface="wan"
    [[ "$scenario" == no_change || "$scenario" == no_change_hc_fail ]] && { a_hc="http://hc.example/a-secret"; aaaa_hc="http://hc.example/aaaa-secret"; }
    PATH="$MOCKBIN:$PATH" \
    TEST_SIGNAL="${RUN_SIGNAL:-TERM}" \
    TEST_HTTPS_TARGET="${RUN_HTTPS_TARGET:-svc.example.com}" \
    CLOUDFLARE_DDNS_HTTPS_ALLOWED_TARGETS="${RUN_HTTPS_ALLOWED_TARGETS:-}" \
    TEST_SCENARIO="$scenario" \
    TEST_CURL_LOG="$CURL_LOG" \
    TEST_IP_LOG="$IP_LOG" \
    TEST_SENDMAIL_LOG="$SENDMAIL_LOG" \
    CLOUDFLARE_API_TOKEN="$api_token" \
    CLOUDFLARE_ZONE_ID="$zone_id" \
    CLOUDFLARE_DDNS_HEALTHCHECK_PROVIDER="${RUN_HC_PROVIDER:-healthchecks}" \
    CLOUDFLARE_DDNS_METRICS_FILE="${RUN_METRICS_FILE:-}" \
    A_HC="$a_hc" \
    AAAA_HC="$aaaa_hc" \
    CLOUDFLARE_DDNS_A_SOURCE="${RUN_A_SOURCE:-${ipv4_iface:+inet:$ipv4_iface}}" \
    CLOUDFLARE_DDNS_AAAA_SOURCE="${RUN_AAAA_SOURCE:-${ipv6_iface:+inet6:$ipv6_iface}}" \
    RUNTIME_DIRECTORY="$runtime_dir" \
        bash -c 'export TEST_SCRIPT_PID=$BASHPID; exec "$@"' _ "$SCRIPT" "$@" >"$output" 2>&1
}

run_script_with_systemd_credentials() {
    local scenario="$1" output="$2"
    shift 2
    local runtime_dir="$TEST_TMP/runtime-$scenario"
    local credentials_dir="$TEST_TMP/credentials-$scenario"
    mkdir -p "$runtime_dir" "$credentials_dir"
    printf 'test-token\n' >"$credentials_dir/cloudflare_api_token"
    printf '0123456789abcdef0123456789abcdef\n' >"$credentials_dir/cloudflare_zone_id"
    printf '%s' "${RUN_CREDENTIAL_A_HC:-}" >"$credentials_dir/cloudflare_a_healthcheck"
    printf '%s' "${RUN_CREDENTIAL_AAAA_HC:-}" >"$credentials_dir/cloudflare_aaaa_healthcheck"
    PATH="$MOCKBIN:$PATH" \
    TEST_SIGNAL="${RUN_SIGNAL:-TERM}" \
    TEST_HTTPS_TARGET="${RUN_HTTPS_TARGET:-svc.example.com}" \
    CLOUDFLARE_DDNS_HTTPS_ALLOWED_TARGETS="${RUN_HTTPS_ALLOWED_TARGETS:-}" \
    TEST_SCENARIO="$scenario" \
    TEST_CURL_LOG="$CURL_LOG" \
    TEST_IP_LOG="$IP_LOG" \
    TEST_SENDMAIL_LOG="$SENDMAIL_LOG" \
    CLOUDFLARE_DDNS_A_SOURCE="external" \
    CLOUDFLARE_DDNS_AAAA_SOURCE="external" \
    CLOUDFLARE_API_TOKEN="" \
    CLOUDFLARE_ZONE_ID="" \
    A_HC="${RUN_A_HC:-}" \
    AAAA_HC="${RUN_AAAA_HC:-}" \
    CLOUDFLARE_DDNS_HEALTHCHECK_PROVIDER="${RUN_HC_PROVIDER:-healthchecks}" \
    CREDENTIALS_DIRECTORY="$credentials_dir" \
    RUNTIME_DIRECTORY="$runtime_dir" \
        bash -c 'export TEST_SCRIPT_PID=$BASHPID; exec "$@"' _ "$SCRIPT" "$@" >"$output" 2>&1
}

expect_success() {
    local name="$1" scenario="$2"
    shift 2
    local output="$TEST_TMP/$name.out"
    reset_logs
    if ! run_script "$scenario" "$output" "$@"; then
        cat "$output" >&2
        fail "$name failed"
    fi
    printf 'ok - %s\n' "$name"
}

expect_failure() {
    local name="$1" scenario="$2"
    shift 2
    local output="$TEST_TMP/$name.out"
    reset_logs
    if run_script "$scenario" "$output" "$@"; then
        cat "$output" >&2
        fail "$name unexpectedly succeeded"
    fi
    printf 'ok - %s\n' "$name"
}

expect_success "create A does not retry POST" create_a -4 example.com
post_line=$(grep 'method=POST' "$CURL_LOG")
[[ $(grep -c 'method=POST' "$CURL_LOG") -eq 1 ]] || fail "expected exactly one POST"
[[ "$post_line" != *"--retry"* ]] || fail "POST curl command included --retry"
[[ "$post_line" == *'/dns_records/batch'* ]] || fail "creation did not use batch endpoint"
assert_contains "$CURL_LOG" "raw=-q"
assert_contains "$CURL_LOG" "--output"
assert_not_contains "$CURL_LOG" "--retry-all-errors"
assert_not_contains "$CURL_LOG" "Authorization: Bearer test-token"
assert_contains "$SENDMAIL_LOG" "Cloudflare DDNS for example.com updated"
assert_contains "$SENDMAIL_LOG" "Created A record for example.com: 8.8.8.42"

reset_logs
credentials_output="$TEST_TMP/systemd credentials are supported.out"
if ! run_script_with_systemd_credentials create_a "$credentials_output" -4 example.com; then
    cat "$credentials_output" >&2
    fail "systemd credentials are supported failed"
fi
assert_contains "$CURL_LOG" "--config"
assert_not_contains "$CURL_LOG" "Authorization: Bearer test-token"
assert_not_contains "$CURL_LOG" "config=-"
printf 'ok - systemd credentials are supported\n'

expect_failure "lock contention creates no auth file" lock_held -4 example.com
assert_contains "$TEST_TMP/lock contention creates no auth file.out" "Another instance is already running"
[[ ! -s "$CURL_LOG" ]] || fail "lock contention reached curl"
for run_dir in "$TEST_TMP/runtime-lock_held"/run.*; do
    [[ ! -e "$run_dir" ]] || fail "lock contention created a temporary run directory"
done

expect_failure "GET failure prints response body" get_failure -4 example.com
assert_contains "$TEST_TMP/GET failure prints response body.out" "Cloudflare API request failed while listing A records:"
assert_contains "$TEST_TMP/GET failure prints response body.out" "bad token fixture"

expect_failure "HTTP 200 API failure is rejected" api_envelope_failure -4 example.com
assert_contains "$TEST_TMP/HTTP 200 API failure is rejected.out" "HTTP 200 failure fixture"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_failure "malformed API JSON is rejected" malformed_api -4 example.com
assert_contains "$TEST_TMP/malformed API JSON is rejected.out" "invalid JSON response"

expect_failure "missing list result is rejected" missing_result -4 example.com
assert_contains "$TEST_TMP/missing list result is rejected.out" "invalid list A records response"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_failure "string success flag is rejected" string_success -4 example.com
assert_contains "$TEST_TMP/string success flag is rejected.out" "Cloudflare API error"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_failure "duplicate count uses filtered result length" duplicate -4 example.com
assert_contains "$TEST_TMP/duplicate count uses filtered result length.out" "Found 2 A records"
assert_not_contains "$CURL_LOG" "method=PATCH"
assert_not_contains "$CURL_LOG" "method=POST"

expect_failure "multi-page exact record query is refused" multi_page -4 example.com
assert_contains "$TEST_TMP/multi-page exact record query is refused.out" "Found more than one page of A records"
assert_not_contains "$CURL_LOG" "method=PATCH"
assert_not_contains "$CURL_LOG" "method=POST"

expect_success "broad total_count does not cause duplicate failure" broad_total_count -4 example.com
assert_not_contains "$CURL_LOG" "method=PATCH"
assert_not_contains "$CURL_LOG" "method=POST"

expect_success "retried GET output is isolated" retry_then_success -4 example.com
assert_contains "$CURL_LOG" "--output"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_success "TTL 60 is accepted and patched" ttl60 -4 -t 60 example.com
patch_line=$(grep '/dns_records/batch' "$CURL_LOG")
[[ "$patch_line" == *'"ttl":60'* ]] || fail "PATCH payload did not set ttl 60"
[[ "$patch_line" == *'"proxied":false'* ]] || fail "PATCH payload did not disable proxying"
assert_not_contains "$CURL_LOG" '"content":"8.8.8.42"'
expect_success "zero-prefixed TTL is sent in decimal" ttl60 -4 -t 060 example.com
assert_contains "$CURL_LOG" '"ttl":60'
expect_success "zero-prefixed TTL matches existing TTL" lowercase -4 -t 03600 example.com
assert_not_contains "$CURL_LOG" '/dns_records/batch'
expect_failure "oversized TTL is rejected before requests" lowercase -4 -t 18446744073709551676 example.com
[[ ! -s "$CURL_LOG" ]] || fail "oversized TTL reached curl"

expect_success "proxied-only drift patches only proxy state" proxied_only -4 example.com
patch_line=$(grep '/dns_records/batch' "$CURL_LOG")
[[ "$patch_line" == *'"patches":[{"id":"A1","proxied":false}]'* ]] || fail "proxied-only patch was not minimal"

expect_success "invalid provider output falls back" invalid_provider_fallback -4 example.com
assert_contains "$TEST_TMP/invalid provider output falls back.out" "Current IPv4 is 8.8.8.43"
for ip_provider in 'cdn-cgi/trace' 'icanhazip.com'; do
    provider_request=$(grep "url=https://[^ ]*$ip_provider " "$CURL_LOG")
    [[ "$provider_request" == *'--noproxy *'* ]] || fail "IP provider can use a proxy"
done
api_request=$(grep 'url=https://api.cloudflare.com/client/v4/.*dns_records ' "$CURL_LOG")
[[ "$api_request" != *'--noproxy'* ]] || fail "Cloudflare API requests should honor the proxy environment"

expect_success "invalid IPv6 provider output falls back" invalid_provider_fallback -6 example.com
assert_contains "$TEST_TMP/invalid IPv6 provider output falls back.out" "Current IPv6 is 2606:4700:4700::43"

expect_success "compressed trailing colon falls back" ipv6_bad_trailing -6 example.com
assert_contains "$TEST_TMP/compressed trailing colon falls back.out" "Current IPv6 is 2606:4700:4700::43"
assert_contains "$CURL_LOG" 'url=https://icanhazip.com '
expect_success "full trailing colon falls back" ipv6_bad_full_trailing -6 example.com
assert_contains "$TEST_TMP/full trailing colon falls back.out" "Current IPv6 is 2606:4700:4700::43"
assert_contains "$CURL_LOG" 'url=https://icanhazip.com '

expect_failure "non-public provider addresses are rejected" private_provider -4 example.com
assert_contains "$TEST_TMP/non-public provider addresses are rejected.out" "Failed to determine external IP"
[[ $(grep -Ec 'cdn-cgi|icanhazip|ifconfig.co' "$CURL_LOG") -eq 3 ]] || fail "did not try every IP provider"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_failure "non-public IPv6 provider addresses are rejected" private_provider -6 example.com
assert_contains "$TEST_TMP/non-public IPv6 provider addresses are rejected.out" "Failed to determine external IP"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_success "record is lowercased and queried exactly" lowercase -4 Example.COM.
assert_contains "$CURL_LOG" "name_exact=example.com"

expect_success "interface IPv6 skips unstable addresses" ipv6_iface -6 example.com
assert_contains "$TEST_TMP/interface IPv6 skips unstable addresses.out" "Current IPv6 is 2606:4700:4700::42"
assert_contains "$IP_LOG" "-j -6 addr show dev eth0"

RUN_AAAA_SOURCE='inet6:en*'
expect_success "IPv6 interface prefix excludes unrelated interfaces" ipv6_interface_prefix -6 example.com
assert_contains "$IP_LOG" "-j -6 addr show"
assert_contains "$CURL_LOG" "--interface host!2606:4700:4700::43"
assert_contains "$CURL_LOG" '"content":"2606:4700:4700::43"'

RUN_AAAA_SOURCE='inet6:missing*'
expect_failure "IPv6 interface prefix without matches fails before publication" ipv6_interface_prefix -6 example.com
assert_not_contains "$CURL_LOG" "/dns_records/batch"
unset RUN_AAAA_SOURCE

expect_success "published deprecated IPv6 is replaced" ipv6_deprecated_published -6 example.com
assert_contains "$TEST_TMP/published deprecated IPv6 is replaced.out" "Current IPv6 is 2606:4700:4700::43"
assert_contains "$CURL_LOG" '"content":"2606:4700:4700::43"'

expect_success "interface IPv4 is selected and source-bound verified" ipv4_iface -4 example.com
assert_contains "$TEST_TMP/interface IPv4 is selected and source-bound verified.out" "Current IPv4 is 8.8.4.4"
assert_contains "$CURL_LOG" "--interface host!8.8.4.4"

expect_failure "interface IPv4 mismatch fails closed" ipv4_mismatch -4 example.com
assert_contains "$TEST_TMP/interface IPv4 mismatch fails closed.out" "does not match externally observed address"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_failure "ambiguous interface IPv4 fails closed" ipv4_ambiguous -4 example.com
assert_contains "$TEST_TMP/ambiguous interface IPv4 fails closed.out" "found 2"

expect_success "equivalent IPv6 forms do not cause drift" ipv6_equivalent -6 example.com
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_failure "equal-lifetime IPv6 candidates fail closed" ipv6_tie -6 example.com
assert_contains "$TEST_TMP/equal-lifetime IPv6 candidates fail closed.out" "equally preferred"

expect_success "longest-lived IPv6 candidate is selected" ipv6_longest -6 example.com
assert_contains "$TEST_TMP/longest-lived IPv6 candidate is selected.out" "Current IPv6 is 2606:4700:4700::43"

expect_success "published preferred IPv6 wins over longer lifetime" ipv6_published -6 example.com
assert_contains "$TEST_TMP/published preferred IPv6 wins over longer lifetime.out" "Current IPv6 is 2606:4700:4700::42"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

RUN_AAAA_SOURCE=inet6:eth0:0:0:0:0:0:0:0:43
expect_success "IPv6 token overrides an eligible published address" ipv6_published -6 example.com
assert_contains "$CURL_LOG" '"content":"2606:4700:4700::43"'

RUN_AAAA_SOURCE=inet6:eth0:::44
expect_failure "IPv6 token with no usable match fails before publication" ipv6_published -6 example.com
assert_not_contains "$CURL_LOG" "/dns_records/batch"

RUN_AAAA_SOURCE=inet6:eth0:2606:4700::43
expect_failure "IPv6 token rejects a nonzero network half" ipv6_published -6 example.com
assert_contains "$TEST_TMP/IPv6 token rejects a nonzero network half.out" "Invalid IPv6 token"
assert_not_contains "$CURL_LOG" "/dns_records/batch"
unset RUN_AAAA_SOURCE

expect_success "IPv6 fallback excludes equivalent published form" ipv6_fallback_equivalent -6 example.com
assert_contains "$TEST_TMP/IPv6 fallback excludes equivalent published form.out" "Current IPv6 is 2606:4700:4700::43"
assert_contains "$CURL_LOG" '"content":"2606:4700:4700::43"'

expect_success "empty HTTPS parameters gain only address hints" https_empty -4 -s example.com
assert_contains "$CURL_LOG" 'ipv4hint=\"8.8.8.42\"'
assert_not_contains "$CURL_LOG" 'alpn='
expect_success "new HTTPS records contain only address hints" https_create -4 -s example.com
assert_contains "$CURL_LOG" '"posts":[{"type":"HTTPS"'
assert_not_contains "$CURL_LOG" 'alpn='
expect_failure "HTTPS AliasMode prevents every planned mutation" https_alias -4 -s example.com
assert_contains "$TEST_TMP/HTTPS AliasMode prevents every planned mutation.out" 'AliasMode (priority 0)'
assert_not_contains "$CURL_LOG" '/dns_records/batch'
[[ ! -s "$SENDMAIL_LOG" ]] || fail "AliasMode refusal sent a change notification"

RUN_HTTPS_ALLOWED_TARGETS=svc.example.com
expect_success "HTTPS update preserves unrelated SvcParams" https_preserve -4 -s example.com
https_patch=$(grep '/dns_records/batch' "$CURL_LOG" | tail -n 1)
[[ "$https_patch" == *'alpn=\"h3,h2\"'* ]] || fail "HTTPS payload did not preserve existing ALPN"
[[ "$https_patch" == *'port=\"8443\"'* ]] || fail "HTTPS payload did not preserve port"
[[ "$https_patch" == *'ech=\"abc\"'* ]] || fail "HTTPS payload did not preserve ech"
[[ "$https_patch" == *'ipv4hint=\"8.8.8.42\"'* ]] || fail "HTTPS payload did not refresh ipv4hint"
[[ "$https_patch" == *'ipv6hint=2606:4700:4700::1'* ]] || fail "HTTPS payload did not preserve ipv6hint"
[[ "$https_patch" == *'"priority":2'* ]] || fail "HTTPS payload did not preserve priority"
[[ "$https_patch" == *'"target":"svc.example.com"'* ]] || fail "HTTPS payload did not preserve target"

RUN_HTTPS_ALLOWED_TARGETS=svc6.example.com
expect_success "IPv6-only HTTPS update preserves IPv4 hint" https_preserve_v6 -6 -s example.com
https_patch=$(grep '/dns_records/batch' "$CURL_LOG" | tail -n 1)
[[ "$https_patch" == *'ipv4hint=8.8.8.9'* ]] || fail "HTTPS payload did not preserve ipv4hint"
[[ "$https_patch" == *'ipv6hint=\"2606:4700:4700::42\"'* ]] || fail "HTTPS payload did not refresh ipv6hint"

unset RUN_HTTPS_ALLOWED_TARGETS

expect_failure "unapproved HTTPS target prevents all mutations" https_target -4 -s example.com
assert_contains "$TEST_TMP/unapproved HTTPS target prevents all mutations.out" 'outside the managed hostname'
assert_not_contains "$CURL_LOG" '/dns_records/batch'
[[ ! -s "$SENDMAIL_LOG" ]] || fail "refused HTTPS target sent a change notification"

RUN_HTTPS_TARGET=EXAMPLE.COM.
expect_success "HTTPS target matching managed hostname is allowed" https_target -4 -s example.com
assert_contains "$CURL_LOG" '"target":"EXAMPLE.COM."'
unset RUN_HTTPS_TARGET

RUN_HTTPS_ALLOWED_TARGETS='other.example.com,SVC.EXAMPLE.COM.'
expect_success "HTTPS allowlist normalizes case and final dot" https_target -4 -s example.com
assert_contains "$CURL_LOG" '"target":"svc.example.com"'
RUN_HTTPS_TARGET=svc.example.com.evil.example
expect_failure "HTTPS allowlist matches whole names" https_target -4 -s example.com
assert_not_contains "$CURL_LOG" '/dns_records/batch'
unset RUN_HTTPS_TARGET

RUN_HTTPS_ALLOWED_TARGETS='svc.example.com,'
expect_failure "malformed HTTPS allowlist fails before requests" https_target -4 -s example.com
[[ ! -s "$CURL_LOG" ]] || fail "invalid HTTPS allowlist reached curl"
expect_success "unused HTTPS allowlist is ignored" lowercase -4 example.com
unset RUN_HTTPS_ALLOWED_TARGETS

expect_success "HTTPS TTL-only patch omits data" https_ttl_only -4 -s example.com
https_patch=$(grep '/dns_records/batch' "$CURL_LOG")
[[ "$https_patch" == *'"id":"H1","ttl":3600'* ]] || fail "HTTPS TTL patch missing"
[[ "$https_patch" != *'"id":"H1","data"'* ]] || fail "HTTPS TTL-only patch resent data"

expect_failure "HTTPS escapes fail closed" https_escape -4 -s example.com
assert_contains "$TEST_TMP/HTTPS escapes fail closed.out" "escape sequences"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_success "unchanged HTTPS with an inactive hint list skips the batch" https_inactive_hint_list -4 -s example.com
assert_not_contains "$CURL_LOG" '/dns_records/batch'
[[ ! -s "$SENDMAIL_LOG" ]] || fail "unchanged HTTPS sent a change notification"

expect_success "A AAAA and HTTPS changes use one batch" batch_all -s example.com
[[ $(grep -c '/dns_records/batch' "$CURL_LOG") -eq 1 ]] || fail "expected one batch request"
batch_line=$(grep '/dns_records/batch' "$CURL_LOG")
[[ "$batch_line" == *'"id":"A1"'* && "$batch_line" == *'"id":"AAAA1"'* && "$batch_line" == *'"id":"H1"'* ]] || fail "batch omitted a planned record"

expect_success "only AAAA drift produces one patch" only_aaaa -s example.com
batch_line=$(grep '/dns_records/batch' "$CURL_LOG")
[[ "$batch_line" == *'"id":"AAAA1"'* ]] || fail "AAAA patch missing"
[[ "$batch_line" != *'"id":"A1"'* && "$batch_line" != *'"id":"H1"'* ]] || fail "unchanged record was included"

expect_success "no changes skips batch and pings healthchecks" no_change -s example.com
assert_not_contains "$CURL_LOG" "/dns_records/batch"
assert_contains "$CURL_LOG" "http://hc.example/a"
assert_contains "$CURL_LOG" "http://hc.example/aaaa"
hc_line=$(grep 'url=http://hc.example/a-secret ' "$CURL_LOG")
[[ "$hc_line" == *'--retry 1'* && "$hc_line" != *'--retry 5'* ]] || fail "healthcheck did not use the short retry profile"

expect_success "missing A and changed AAAA share one batch" mixed_create_update example.com
batch_line=$(grep '/dns_records/batch' "$CURL_LOG")
[[ "$batch_line" == *'"posts":[{"type":"A"'* ]] || fail "A post missing from mixed batch"
[[ "$batch_line" == *'"patches":[{"id":"AAAA1"'* ]] || fail "AAAA patch missing from mixed batch"

expect_failure "duplicate HTTPS prevents batch" duplicate_https -4 -s example.com
assert_contains "$TEST_TMP/duplicate HTTPS prevents batch.out" "Found 2 HTTPS records"
assert_not_contains "$CURL_LOG" "/dns_records/batch"

expect_failure "batch operation error reports no completed changes" batch_failure -s example.com
assert_contains "$TEST_TMP/batch operation error reports no completed changes.out" "invalid HTTPS fixture"
assert_not_contains "$TEST_TMP/batch operation error reports no completed changes.out" "Updated A record"
[[ ! -s "$SENDMAIL_LOG" ]] || fail "failed batch sent an email notification"

expect_failure "batch timeout is not retried" batch_timeout -s example.com
[[ $(grep -c '/dns_records/batch' "$CURL_LOG") -eq 1 ]] || fail "timed-out batch was retried"
assert_contains "$TEST_TMP/batch timeout is not retried.out" "outcome may be ambiguous"

expect_failure "batch count mismatch is rejected" batch_count_mismatch -s example.com
assert_contains "$TEST_TMP/batch count mismatch is rejected.out" "did not account for every planned operation"

expect_failure "batch success with errors is rejected" batch_success_errors -s example.com
assert_contains "$TEST_TMP/batch success with errors is rejected.out" "operation warning fixture"

expect_failure "batch response without errors array is rejected" batch_missing_errors -s example.com
assert_contains "$TEST_TMP/batch response without errors array is rejected.out" "invalid DNS batch response"

for inconsistent_batch in batch_wrong_patch batch_wrong_create batch_duplicate_ids batch_multiple_envelopes; do
    expect_failure "$inconsistent_batch is rejected" "$inconsistent_batch" -s example.com
    [[ $(grep -c '/dns_records/batch' "$CURL_LOG") -eq 1 ]] || fail "expected one batch request"
    if [[ "$inconsistent_batch" == batch_multiple_envelopes ]]; then
        assert_contains "$TEST_TMP/$inconsistent_batch is rejected.out" 'invalid JSON response'
    else
        assert_contains "$TEST_TMP/$inconsistent_batch is rejected.out" 'did not account for every planned operation'
    fi
    assert_not_contains "$TEST_TMP/$inconsistent_batch is rejected.out" 'Updated'
    [[ ! -s "$SENDMAIL_LOG" ]] || fail "inconsistent batch sent a change notification"
done

expect_success "healthcheck delivery failure is nonfatal and redacted" no_change_hc_fail -s example.com
assert_contains "$TEST_TMP/healthcheck delivery failure is nonfatal and redacted.out" "A healthcheck ping failed"
assert_not_contains "$TEST_TMP/healthcheck delivery failure is nonfatal and redacted.out" "a-secret"

# Exercise both families and real query-string URLs without external traffic.
RUN_A_HC='http://hc.example/a-secret?status=up&msg=OK&ping='
RUN_AAAA_HC='http://hc.example/aaaa-secret?status=up&msg=OK&ping='
RUN_HC_PROVIDER=uptime-kuma
expect_failure "Kuma failures send down for both families" batch_failure -s example.com
assert_contains "$CURL_LOG" 'url=http://hc.example/a-secret?msg=OK&ping=&status=down '
assert_contains "$CURL_LOG" 'url=http://hc.example/aaaa-secret?msg=OK&ping=&status=down '
assert_not_contains "$CURL_LOG" 'status=up'
assert_not_contains "$CURL_LOG" '/fail'

RUN_A_HC='http://hc.example/a-secret?status=down&msg=OK&status=up&ping='
expect_success "Kuma success replaces existing status parameters" lowercase -4 example.com
assert_contains "$CURL_LOG" 'url=http://hc.example/a-secret?msg=OK&ping=&status=up '
assert_not_contains "$CURL_LOG" 'status=down'

RUN_A_HC='http://hc.example/a-secret'
expect_success "Kuma success supports URLs without a query" lowercase -4 example.com
assert_contains "$CURL_LOG" 'url=http://hc.example/a-secret?status=up '

RUN_HC_PROVIDER=healthchecks
RUN_A_HC='http://hc.example/a-secret/?tag=test'
expect_failure "Healthchecks failure appends path before query" get_failure -4 example.com
assert_contains "$CURL_LOG" 'url=http://hc.example/a-secret/fail?tag=test '
assert_not_contains "$CURL_LOG" 'aaaa-secret'

RUN_HC_PROVIDER=invalid
expect_failure "unknown healthcheck provider fails before requests" lowercase -4 example.com
[[ ! -s "$CURL_LOG" ]] || fail "invalid monitoring provider reached curl"
unset RUN_A_HC RUN_AAAA_HC RUN_HC_PROVIDER

RUN_CREDENTIAL_A_HC='http://hc.example/a-secret?status=up&msg=DNS%20updated&ping='
RUN_CREDENTIAL_AAAA_HC='http://hc.example/aaaa-secret?status=up&msg=DNS%20updated&ping='
RUN_HC_PROVIDER=uptime-kuma
reset_logs
credential_hc_output="$TEST_TMP/credential monitoring.out"
run_script_with_systemd_credentials no_change "$credential_hc_output" -s example.com || fail "credential monitoring failed"
assert_contains "$CURL_LOG" 'url=http://hc.example/a-secret?msg=DNS%20updated&ping=&status=up '
assert_contains "$CURL_LOG" 'url=http://hc.example/aaaa-secret?msg=DNS%20updated&ping=&status=up '
while IFS= read -r curl_line; do
    [[ "${curl_line#* raw=}" != *secret* ]] || fail "monitoring URL appeared in curl arguments"
done <"$CURL_LOG"
printf 'ok - monitoring credentials preserve percent encoding without exposing curl arguments\n'

reset_logs
if run_script_with_systemd_credentials batch_failure "$credential_hc_output" -s example.com; then
    fail "credential monitoring batch failure unexpectedly succeeded"
fi
assert_contains "$CURL_LOG" 'url=http://hc.example/a-secret?msg=DNS%20updated&ping=&status=down '
assert_contains "$CURL_LOG" 'url=http://hc.example/aaaa-secret?msg=DNS%20updated&ping=&status=down '
printf 'ok - credential monitoring reports failures for both families\n'

RUN_A_HC='http://hc.example/override-secret'
reset_logs
run_script_with_systemd_credentials lowercase "$credential_hc_output" -4 example.com || fail "monitoring override failed"
assert_contains "$CURL_LOG" 'url=http://hc.example/override-secret?status=up '
assert_not_contains "$CURL_LOG" 'msg=DNS%20updated'
printf 'ok - monitoring environment overrides credentials\n'
unset RUN_A_HC RUN_CREDENTIAL_A_HC RUN_CREDENTIAL_AAAA_HC RUN_HC_PROVIDER

RUN_A_HC=$'http://hc.example/secret\nurl = "http://injected.example"'
expect_success "multiline monitoring URL is rejected without changing DNS result" lowercase -4 example.com
assert_contains "$TEST_TMP/multiline monitoring URL is rejected without changing DNS result.out" 'A healthcheck URL contains a newline'
assert_not_contains "$CURL_LOG" 'config=-'
assert_not_contains "$TEST_TMP/multiline monitoring URL is rejected without changing DNS result.out" 'secret'
unset RUN_A_HC

# Signal the actual updater process while its mocked GET is in flight.
# The mock returns immediately so no child process is left behind.
RUN_A_HC=http://hc.example/a-secret
for RUN_SIGNAL in TERM INT HUP; do
    reset_logs
    signal_output="$TEST_TMP/signal-$RUN_SIGNAL.out"
    if run_script signal_exit "$signal_output" -4 example.com; then
        fail "$RUN_SIGNAL unexpectedly succeeded"
    else
        signal_rc=$?
    fi
    case "$RUN_SIGNAL" in TERM) expected_rc=143;; INT) expected_rc=130;; HUP) expected_rc=129;; esac
    [[ "$signal_rc" == "$expected_rc" ]] || fail "$RUN_SIGNAL returned $signal_rc instead of $expected_rc"
    assert_contains "$signal_output" "Interrupted by SIG$RUN_SIGNAL"
    [[ $(grep -c 'url=http://hc.example/a-secret/fail ' "$CURL_LOG") == 1 ]] || fail "$RUN_SIGNAL did not report failure exactly once"
    assert_not_contains "$CURL_LOG" '/dns_records/batch'
    [[ ! -s "$SENDMAIL_LOG" ]] || fail "$RUN_SIGNAL sent a change notification"
    for run_dir in "$TEST_TMP/runtime-signal_exit"/run.*; do
        [[ ! -e "$run_dir" ]] || fail "$RUN_SIGNAL left temporary credentials or responses behind"
    done
    printf 'ok - SIG%s reports failure and cleans temporary files\n' "$RUN_SIGNAL"
done
unset RUN_A_HC RUN_SIGNAL

invalid_credential_output="$TEST_TMP/invalid zone id.out"
reset_logs
if RUN_ZONE_ID=not-a-zone-id run_script create_a "$invalid_credential_output" -4 example.com; then
    fail "invalid zone id unexpectedly succeeded"
fi
assert_contains "$invalid_credential_output" "32-character hexadecimal"
assert_not_contains "$CURL_LOG" "https://api.cloudflare.com"
printf 'ok - invalid zone id is rejected before API calls\n'

RUN_AAAA_SOURCE=invalid
expect_success "unused family source is ignored" lowercase -4 example.com
[[ ! -s "$IP_LOG" ]] || fail "unused AAAA interface policy invoked ip"
unset RUN_AAAA_SOURCE

expect_failure "extra positional arguments are rejected" lowercase -4 example.com extra
[[ ! -s "$CURL_LOG" ]] || fail "extra arguments reached curl"

unsafe_token_output="$TEST_TMP/unsafe token.out"
reset_logs
if RUN_API_TOKEN=$'bad\ntoken' run_script create_a "$unsafe_token_output" -4 example.com; then
    fail "unsafe token unexpectedly succeeded"
fi
assert_contains "$unsafe_token_output" "unsafe for curl configuration"
printf 'ok - unsafe curl-config token is rejected\n'

expect_success "auth config is private and removed" create_a -4 example.com
assert_contains "$CURL_LOG" "mode=600"
auth_path=$(awk '{for (i=1; i<=NF; i++) if ($i ~ /^config=/) {sub(/^config=/,"",$i); print $i; exit}}' "$CURL_LOG")
[[ -n "$auth_path" && ! -e "$auth_path" ]] || fail "temporary auth config was not removed"

RUN_METRICS_FILE="$TEST_TMP/ddns report.prom"
expect_success "unchanged DNS writes success metrics" no_change example.com
[[ $(stat -c '%a' "$RUN_METRICS_FILE") == 600 ]] || fail "default metrics file was not private"
assert_contains "$RUN_METRICS_FILE" 'cloudflare_ddns_success{record="example.com"} 1'
grep -Eq '^cloudflare_ddns_last_run_timestamp_seconds\{record="example.com"\} [0-9]+$' "$RUN_METRICS_FILE" ||
    fail "missing last-run timestamp"

assert_contains "$RUN_METRICS_FILE" 'cloudflare_ddns_reconciliation_duration_seconds{record="example.com"}'
assert_contains "$RUN_METRICS_FILE" 'cloudflare_ddns_public_address_info{record="example.com",family="ipv4"'
assert_contains "$RUN_METRICS_FILE" 'cloudflare_ddns_public_address_info{record="example.com",family="ipv6"'
expect_success "address creation records observed change time" create_a -4 example.com
assert_contains "$RUN_METRICS_FILE" 'cloudflare_ddns_last_address_change_timestamp_seconds{record="example.com",family="ipv4"}'
success_sample=$(grep '^cloudflare_ddns_last_success_timestamp_seconds{' "$RUN_METRICS_FILE")
change_sample=$(grep '^cloudflare_ddns_last_address_change_timestamp_seconds{' "$RUN_METRICS_FILE")

CLOUDFLARE_DDNS_METRICS_MODE=0640 expect_failure "failed batch replaces success metrics" batch_failure -s example.com
[[ $(stat -c '%a' "$RUN_METRICS_FILE") == 640 ]] || fail "metrics mode was not applied to the replacement"
assert_contains "$RUN_METRICS_FILE" 'cloudflare_ddns_success{record="example.com"} 0'
assert_not_contains "$RUN_METRICS_FILE" 'cloudflare_ddns_success{record="example.com"} 1'

assert_contains "$RUN_METRICS_FILE" "$success_sample"
assert_contains "$RUN_METRICS_FILE" "$change_sample"
assert_contains "$RUN_METRICS_FILE" 'cloudflare_ddns_public_address_info{record="example.com",family="ipv4",address="8.8.8.42"} 1'
assert_not_contains "$RUN_METRICS_FILE" 'test-token'

RUN_METRICS_FILE="$TEST_TMP/missing/report.prom"
metrics_output="$TEST_TMP/metrics-error.out"
run_script lowercase "$metrics_output" -4 example.com || fail "metrics write failure changed the DNS exit status"
assert_contains "$metrics_output" "Could not write DDNS metrics"
unset RUN_METRICS_FILE

printf 'All tests passed.\n'
