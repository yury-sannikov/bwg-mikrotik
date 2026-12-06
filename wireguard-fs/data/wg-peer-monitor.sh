#!/bin/sh
#
# WireGuard peer endpoint metrics monitor for Home Assistant.
# Runs from cron once per minute.
#

set -u

# cron starts jobs with a stripped environment, so the container's Docker ENV
# (MON_*) is not visible here. Pull those vars from PID 1's environment.
if [ -r /proc/1/environ ]; then
    while IFS= read -r _envline; do
        case "$_envline" in
            MON_*) export "$_envline" ;;
        esac
    done <<EOF
$(tr '\0' '\n' < /proc/1/environ)
EOF
    unset _envline
fi

MON_ENABLED="${MON_ENABLED:-1}"
[ "$MON_ENABLED" = "1" ] || exit 0

MON_WG_INTERFACE="${MON_WG_INTERFACE:-wg2}"
MON_WG_PEER_PREFIX="${MON_WG_PEER_PREFIX:-}"
MON_HA_URL="${MON_HA_URL:-}"
MON_HA_TOKEN="${MON_HA_TOKEN:-}"
MON_BASE_NAME="${MON_BASE_NAME:-msk}"
MON_CURL_TIMEOUT="${MON_CURL_TIMEOUT:-5}"
MON_VERBOSE="${MON_VERBOSE:-0}"

log() {
    [ "$MON_VERBOSE" = "1" ] && echo "[wg-peer-monitor] $*" >&2
    return 0
}

check_requirements() {
    command -v bwg >/dev/null 2>&1 || { echo "[wg-peer-monitor] bwg not found" >&2; return 1; }
    command -v jq >/dev/null 2>&1 || { echo "[wg-peer-monitor] jq not found" >&2; return 1; }
    command -v curl >/dev/null 2>&1 || { echo "[wg-peer-monitor] curl not found" >&2; return 1; }
    [ -n "$MON_HA_URL" ] || { echo "[wg-peer-monitor] MON_HA_URL is empty" >&2; return 1; }
    [ -n "$MON_HA_TOKEN" ] || { echo "[wg-peer-monitor] MON_HA_TOKEN is empty" >&2; return 1; }
    [ -n "$MON_WG_PEER_PREFIX" ] || { echo "[wg-peer-monitor] MON_WG_PEER_PREFIX is empty" >&2; return 1; }
    return 0
}

report_metric() {
    RM_STATE=$1
    RM_METRIC=$2
    RM_METRIC_FRIENDLY=$3
    RM_UNIT=$4
    RM_EXTRA_ATTRS=$5
    RM_DATE_UPD=$(date +'%Y/%m/%d %H:%M:%S')

    ATTRS_JSON="\"last_updated\":\"$RM_DATE_UPD\",\"friendly_name\":\"$RM_METRIC_FRIENDLY\""
    if [ -n "$RM_UNIT" ]; then
        ATTRS_JSON="$ATTRS_JSON,\"unit_of_measurement\":\"$RM_UNIT\""
    fi
    if [ -n "$RM_EXTRA_ATTRS" ]; then
        ATTRS_JSON="$ATTRS_JSON,$RM_EXTRA_ATTRS"
    fi

    curl -sS -m "$MON_CURL_TIMEOUT" -X POST \
        -H "Authorization: Bearer $MON_HA_TOKEN" \
        -H "Content-Type: application/json" \
        -d "{\"state\": \"$RM_STATE\", \"attributes\": {$ATTRS_JSON}}" \
        "${MON_HA_URL}/api/states/sensor.$RM_METRIC" >/dev/null || {
        echo "[wg-peer-monitor] failed to report metric: $RM_METRIC" >&2
        return 1
    }
}

direction_to_metric() {
    case "$1" in
        initiator) echo "out" ;;
        responder) echo "in" ;;
        *) echo "unknown" ;;
    esac
}

endpoint_to_metric_token() {
    ENDPOINT_STR=$1
    # Local socket. Stable across masquerade / rebinding of the peer's source port.
    BIND_PORT_OVERRIDE=${2-}

    if [ -z "$ENDPOINT_STR" ] || [ "$ENDPOINT_STR" = "null" ]; then
        echo "unknown_0"
        return
    fi

    if [ "${ENDPOINT_STR#\[}" != "$ENDPOINT_STR" ]; then
        HOST=$(echo "$ENDPOINT_STR" | sed -E 's/^\[([^]]+)\]:.*/\1/')
        PORT=$(echo "$ENDPOINT_STR" | sed -E 's/^.*:([0-9]+)$/\1/')
    else
        HOST=${ENDPOINT_STR%:*}
        PORT=${ENDPOINT_STR##*:}
    fi

    if echo "$HOST" | grep -q ':'; then
        FIRST_HEXTET=$(echo "$HOST" | awk -F: '{for(i=1;i<=NF;i++) if($i!=""){print $i; exit}}')
        LAST_HEXTET=$(echo "$HOST" | awk -F: '{for(i=NF;i>=1;i--) if($i!=""){print $i; exit}}')
        HOST_CRC=$(printf '%s' "$HOST" | cksum | awk '{print $1}')
        HOST_CRC_SHORT=$(printf '%s' "$HOST_CRC" | cut -c1-5)
        HOST_TOKEN="v6_${FIRST_HEXTET}_${LAST_HEXTET}_${HOST_CRC_SHORT}"
    else
        HOST_TOKEN=$(echo "$HOST" | tr '.' '_' | tr -cd 'A-Za-z0-9_')
    fi

    if echo "${BIND_PORT_OVERRIDE:-}" | grep -Eq '^[0-9]+$' && [ "$BIND_PORT_OVERRIDE" -gt 0 ]; then
        PORT_TOKEN=$BIND_PORT_OVERRIDE
    else
        PORT_TOKEN=$(echo "$PORT" | tr -cd '0-9')
    fi
    [ -n "$HOST_TOKEN" ] || HOST_TOKEN="unknown"
    [ -n "$PORT_TOKEN" ] || PORT_TOKEN="0"
    echo "${HOST_TOKEN}_${PORT_TOKEN}"
}

report_endpoint_metrics() {
    ENDPOINT=$1
    DIRECTION_RAW=$2
    RTT_MS=$3
    STATE=$4
    LAST_RX_AGO_SEC=$5
    AVG_LOSS_PER_1000=$6
    TX_RANK=$7
    RX_BYTES=$8
    TX_BYTES=$9
    EFFECTIVE_WEIGHT=${10}
    BIND_PORT=${11}

    DIR=$(direction_to_metric "$DIRECTION_RAW")
    # Initiators are named by the configured destination port. Only a
    # responder's remote port is the peer's source port, which NAT can change.
    if [ "$DIRECTION_RAW" = "responder" ]; then
        EP_TOKEN=$(endpoint_to_metric_token "$ENDPOINT" "$BIND_PORT")
    else
        EP_TOKEN=$(endpoint_to_metric_token "$ENDPOINT")
    fi
    METRIC_STEM="${MON_WG_INTERFACE}_uplink_${DIR}_${EP_TOKEN}"
    EP_ATTRS="\"endpoint\":\"${ENDPOINT}\",\"direction\":\"${DIR}\""
    if echo "${BIND_PORT:-}" | grep -Eq '^[0-9]+$' && [ "$BIND_PORT" -gt 0 ]; then
        EP_ATTRS="$EP_ATTRS,\"bind_port\":${BIND_PORT}"
    fi
    MEASURE_ATTRS="\"state_class\":\"measurement\",${EP_ATTRS}"

    log "reporting ${METRIC_STEM} (${ENDPOINT}, bind ${BIND_PORT:-none})"
    report_metric "$RTT_MS" "${MON_BASE_NAME}_${METRIC_STEM}_rtt_ms" "${METRIC_STEM} RTT" "ms" "$MEASURE_ATTRS"
    report_metric "$STATE" "${MON_BASE_NAME}_${METRIC_STEM}_state" "${METRIC_STEM} State" "" "$EP_ATTRS"
    report_metric "$LAST_RX_AGO_SEC" "${MON_BASE_NAME}_${METRIC_STEM}_last_rx_ago_sec" "${METRIC_STEM} Last RX Ago" "s" "$MEASURE_ATTRS"
    report_metric "$AVG_LOSS_PER_1000" "${MON_BASE_NAME}_${METRIC_STEM}_avg_loss_per_1000" "${METRIC_STEM} Average Loss" "" "$MEASURE_ATTRS"
    report_metric "$TX_RANK" "${MON_BASE_NAME}_${METRIC_STEM}_tx_rank" "${METRIC_STEM} TX Rank" "" "$MEASURE_ATTRS"
    report_metric "$RX_BYTES" "${MON_BASE_NAME}_${METRIC_STEM}_rx_bytes" "${METRIC_STEM} RX Bytes" "B" "$MEASURE_ATTRS"
    report_metric "$TX_BYTES" "${MON_BASE_NAME}_${METRIC_STEM}_tx_bytes" "${METRIC_STEM} TX Bytes" "B" "$MEASURE_ATTRS"
    if [ "$EFFECTIVE_WEIGHT" != "-1" ]; then
        report_metric "$EFFECTIVE_WEIGHT" "${MON_BASE_NAME}_${METRIC_STEM}_effective_weight" "${METRIC_STEM} Effective Weight" "" "$MEASURE_ATTRS"
    fi
}

process_wg_peer() {
    if ! ip link show "$MON_WG_INTERFACE" >/dev/null 2>&1; then
        log "interface $MON_WG_INTERFACE does not exist"
        return 0
    fi

    METRICS_JSON=$(bwg metrics "$MON_WG_INTERFACE" "$MON_WG_PEER_PREFIX" 2>/dev/null || true)
    if [ -z "$METRICS_JSON" ]; then
        echo "[wg-peer-monitor] empty output from bwg metrics for ${MON_WG_INTERFACE}/${MON_WG_PEER_PREFIX}" >&2
        return 1
    fi

    ENDPOINT_ROWS=$(echo "$METRICS_JSON" | jq -r '
        .[] | .endpoints[]? |
        [
          (.endpoint // "null"),
          (.direction // "unknown"),
          (.rtt_ms // -1),
          (.state // "unknown"),
          (.last_rx_ago_sec // -1),
          (.avg_loss_per_1000 // -1),
          (.tx_rank // -1),
          (.rx_bytes // -1),
          (.tx_bytes // -1),
          (.effective_weight // -1),
          (if .bind_port == null then -1 else .bind_port end)
        ] | @tsv
    ' 2>/dev/null)

    if [ -z "$ENDPOINT_ROWS" ]; then
        log "no endpoints found for ${MON_WG_INTERFACE}/${MON_WG_PEER_PREFIX}"
        return 0
    fi

    # Responders are named by local bind port, not the peer source port. Several
    # endpoint objects can share one socket after a source-port change; keep
    # the freshest RX, and prefer green when ages match, so a stale object
    # does not create another sensor or overwrite the live one.
    RANKED=$(printf '%s\n' "$ENDPOINT_ROWS" | while IFS='	' read -r ENDPOINT DIRECTION RTT_MS STATE LAST_RX_AGO_SEC AVG_LOSS_PER_1000 TX_RANK RX_BYTES TX_BYTES EFFECTIVE_WEIGHT BIND_PORT; do
        [ -n "$ENDPOINT" ] || continue
        if [ "$DIRECTION" = "responder" ]; then
            KEY="in_$(endpoint_to_metric_token "$ENDPOINT" "$BIND_PORT")"
        else
            KEY="out_$(endpoint_to_metric_token "$ENDPOINT")"
        fi
        if echo "$LAST_RX_AGO_SEC" | grep -Eq '^[0-9]+$'; then
            RX_SORT=$LAST_RX_AGO_SEC
        else
            RX_SORT=999999
        fi
        if [ "$STATE" = "green" ]; then
            STATE_SORT=0
        else
            STATE_SORT=1
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$KEY" "$RX_SORT" "$STATE_SORT" \
            "$ENDPOINT" "$DIRECTION" "$RTT_MS" "$STATE" "$LAST_RX_AGO_SEC" \
            "$AVG_LOSS_PER_1000" "$TX_RANK" "$RX_BYTES" "$TX_BYTES" \
            "$EFFECTIVE_WEIGHT" "$BIND_PORT"
    done | sort -t '	' -k1,1 -k2,2n -k3,3n | awk -F '\t' '!seen[$1]++')

    printf '%s\n' "$RANKED" | while IFS='	' read -r _KEY _RX_SORT _STATE_SORT ENDPOINT DIRECTION RTT_MS STATE LAST_RX_AGO_SEC AVG_LOSS_PER_1000 TX_RANK RX_BYTES TX_BYTES EFFECTIVE_WEIGHT BIND_PORT; do
        [ -n "$ENDPOINT" ] || continue
        report_endpoint_metrics \
            "$ENDPOINT" \
            "$DIRECTION" \
            "$RTT_MS" \
            "$STATE" \
            "$LAST_RX_AGO_SEC" \
            "$AVG_LOSS_PER_1000" \
            "$TX_RANK" \
            "$RX_BYTES" \
            "$TX_BYTES" \
            "$EFFECTIVE_WEIGHT" \
            "$BIND_PORT"
    done
}

check_requirements || exit 0
process_wg_peer
