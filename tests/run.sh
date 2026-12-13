#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/bin" "$scratch/run" "$scratch/credentials"
export FIXTURE=$scratch
zone=0123456789abcdef0123456789abcdef
printf '%s\n' "$zone" > "$scratch/credentials/cloudflare_zone_id"
printf 'fixture-token\n' > "$scratch/credentials/cloudflare_api_token"

cat > "$scratch/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
method=GET family= url= output= config= payload= type= name= source=
retry=false
while (($#)); do
    case $1 in
        -X) method=$2; shift ;;
        -4|-6) family=$1 ;;
        -o|--output) output=$2; shift ;;
        --config) config=$2; shift ;;
        --data-binary) payload=$2; shift ;;
        --retry) retry=true; shift ;;
        --interface) source=$2; shift ;;
        --data-urlencode)
            case $2 in
                type=*) type=${2#type=} ;;
                name.exact=*) name=${2#name.exact=} ;;
            esac
            shift ;;
        http://*|https://*) url=$1 ;;
    esac
    shift
done
if [[ -n $output ]]; then exec >"$output"; fi
case "$url" in
    *cdn-cgi/trace)
        if [[ $SCENARIO == interface ]]; then
            [[ $source == 'host!8.8.4.4' ]]
            echo 'ip=8.8.4.4'
        elif [[ $SCENARIO == fallback ]]; then echo 'invalid body'
        elif [[ $family == -4 ]]; then echo 'ip=8.8.8.42'
        else echo 'ip=2606:4700:4700::42'; fi
        exit ;;
    *icanhazip.com) echo '8.8.8.43'; exit ;;
    https://api.cloudflare.com/client/v4/zones/0123456789abcdef0123456789abcdef/dns_records*)
        [[ $(stat -c %a "$config") == 600 ]]
        grep -q 'Authorization: Bearer fixture-token' "$config"
        printf '%s\n' "$config" > "$FIXTURE/auth"
        ;;
    *) printf 'Unexpected mocked URL: %s\n' "$url" >&2; exit 97 ;;
esac
printf '%s %s %s\n' "$method" "$type" "$name" >> "$FIXTURE/requests"
if [[ $method == POST && $url == */dns_records/batch ]]; then
    printf '%s\n' "$payload" >> "$FIXTURE/batch"
    [[ $retry == false ]]
    jq -e '((.deletes // []) | length) == 0' <<<"$payload" >/dev/null
    case $SCENARIO in
        timeout) exit 28 ;;
        failed_batch) echo '{"success":false,"errors":[{"message":"fixture refused operation"}]}'; exit ;;
        wrong_id) echo '{"success":true,"errors":[],"result":{"patches":[{"id":"wrong"}],"posts":[]}}'; exit ;;
    esac
    jq -c '{success:true,errors:[],result:{
        patches:[.patches[]? | {id}], posts:[.posts[]? | {id:("new-" + .type),type,name}]
    }}' <<<"$payload"
    exit
fi
[[ $method == GET && $name == example.com ]]
if [[ $SCENARIO == auth_failure ]]; then
    echo '{"success":false,"errors":[{"message":"fixture denied access"}]}'
    exit 22
fi
case $type in
    A) record='{"id":"a","content":"8.8.8.42","proxied":false,"ttl":3600}' ;;
    AAAA) record='{"id":"aaaa","content":"2606:4700:4700:0:0:0:0:42","proxied":false,"ttl":3600}' ;;
    HTTPS) record='{"id":"https","ttl":3600,"data":{"priority":1,"target":".","value":"alpn=h2 ipv4hint=8.8.8.9 ipv6hint=2606:4700:4700::42"}}' ;;
    *) exit 98 ;;
esac
case "$SCENARIO:$type" in
    mixed:A) result='[]' ;;
    duplicate:A) result="[$record,$record]" ;;
    mixed:AAAA|failed_batch:AAAA|timeout:AAAA|wrong_id:AAAA)
        result="[$(jq '.content = "2606:4700:4700::9"' <<<"$record")]" ;;
    alias:HTTPS) result="[$(jq '.data.priority = 0' <<<"$record")]" ;;
    *) result="[$record]" ;;
esac
jq -cn --argjson result "$result" '{success:true,errors:[],result:$result,result_info:{total_pages:1}}'
EOF
cat > "$scratch/bin/ip" <<'EOF'
#!/usr/bin/env bash
[[ $* == '-j -4 addr show dev wan' ]] || exit 99
echo '[{"addr_info":[{"family":"inet","local":"8.8.4.4","scope":"global"},{"family":"inet","local":"1.1.1.1","scope":"global","deprecated":true}]}]'
EOF
cat > "$scratch/bin/sendmail" <<'EOF'
#!/usr/bin/env bash
cat > "$FIXTURE/mail"
EOF
chmod +x "$scratch/bin/"*

run() {
    local expected=$1 scenario=$2 status=0
    shift 2
    : > "$scratch/batch"
    : > "$scratch/requests"
    : > "$scratch/mail"
    env -i PATH="$scratch/bin:$PATH" HOME="$scratch" FIXTURE="$scratch" SCENARIO="$scenario" \
        CREDENTIALS_DIRECTORY="$scratch/credentials" RUNTIME_DIRECTORY="$scratch/run" \
        CLOUDFLARE_DDNS_A_SOURCE="${A_SOURCE:-external}" \
        CLOUDFLARE_DDNS_METRICS_FILE="$scratch/metrics" \
        bash "$root/cloudflare-ddns.sh" "$@" >"$scratch/output" 2>&1 || status=$?
    if { [[ $expected == ok ]] && ((status != 0)); } ||
       { [[ $expected == fail ]] && ((status == 0)); }; then
        cat "$scratch/output" >&2
        echo "Unexpected status $status in $scenario" >&2
        exit 1
    fi
    if [[ -s $scratch/auth ]]; then [[ ! -e $(<"$scratch/auth") ]]; fi
    printf 'ok - %s\n' "$scenario"
}

run ok unchanged EXAMPLE.COM
[[ ! -s $scratch/batch ]]
grep -qx 'GET A example.com' "$scratch/requests"
grep -qx 'GET AAAA example.com' "$scratch/requests"
run ok mixed example.com
jq -se 'length == 1 and (.[0] | .posts == [{"type":"A","name":"example.com","content":"8.8.8.42","ttl":3600,"proxied":false}]
    and .patches == [{"id":"aaaa","content":"2606:4700:4700::42"}])' "$scratch/batch" >/dev/null
run ok fallback -4 example.com
jq -e '.patches == [{"id":"a","content":"8.8.8.43"}]' "$scratch/batch" >/dev/null
A_SOURCE=inet:wan run ok interface -4 example.com
jq -e '.patches == [{"id":"a","content":"8.8.4.4"}]' "$scratch/batch" >/dev/null
run ok https -4 -s example.com
jq -e '.patches | length == 1 and .[0].id == "https" and
    (.[0].data.value | contains("alpn=h2") and contains("2606:4700:4700::42") and contains("8.8.8.42"))' \
    "$scratch/batch" >/dev/null
for scenario in duplicate auth_failure alias; do
    run fail "$scenario" -4 -s example.com
    [[ ! -s $scratch/batch && ! -s $scratch/mail ]]
done
success=$(grep '^cloudflare_ddns_last_success_timestamp_seconds{' "$scratch/metrics")
for scenario in failed_batch timeout wrong_id; do
    run fail "$scenario" example.com
    [[ $(wc -l < "$scratch/batch") == 1 && ! -s $scratch/mail ]]
    grep -Fx "$success" "$scratch/metrics" >/dev/null
done
run ok mixed example.com
grep -q 'cloudflare_ddns_success{record="example.com"} 1' "$scratch/metrics"

exec 9>"$scratch/run/example.com.lock"
flock -n 9
run fail locked -4 example.com
[[ ! -s $scratch/requests ]]
flock -u 9
printf 'bad\ntoken\n' > "$scratch/credentials/cloudflare_api_token"
run fail unsafe_token -4 example.com
[[ ! -s $scratch/requests ]]
