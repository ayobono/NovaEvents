#!/usr/bin/env bash
# load_test.sh — stress-test NovaEvents with many organizers, events, and buyers.
#
# Usage:
#   ./scripts/load_test.sh [ORGANIZER_COUNT] [EVENTS_PER_ORGANIZER] [BUYERS_PER_EVENT]
#
# Defaults: 10 organizers, 10 events each, 5 buyers per event.
#
# Prerequisites:
#   - soroban CLI installed and on PATH
#   - A funded identity named "load-test-admin" in the soroban keystore
#   - SOROBAN_NETWORK env var set (e.g. "testnet") or --network flag
#   - CONTRACT_ID env var set to the deployed NovaEvents contract address
#
# The script records wall-clock time for each phase and prints a summary at the
# end showing throughput for event creation, ticket purchases, and read queries.
#
# This script is NOT run in normal CI. It is an optional developer tool for
# measuring on-chain throughput as the number of contracts and events grows.

set -euo pipefail

ORGANIZER_COUNT="${1:-10}"
EVENTS_PER_ORGANIZER="${2:-10}"
BUYERS_PER_EVENT="${3:-5}"

NETWORK="${SOROBAN_NETWORK:-testnet}"
CONTRACT_ID="${CONTRACT_ID:?CONTRACT_ID must be set to the deployed contract address}"
ADMIN_IDENTITY="${ADMIN_IDENTITY:-load-test-admin}"

TOTAL_EVENTS=$(( ORGANIZER_COUNT * EVENTS_PER_ORGANIZER ))
TOTAL_PURCHASES=$(( TOTAL_EVENTS * BUYERS_PER_EVENT ))

echo "========================================================"
echo " NovaEvents load test"
echo "  Organizers  : ${ORGANIZER_COUNT}"
echo "  Events each : ${EVENTS_PER_ORGANIZER}  (total: ${TOTAL_EVENTS})"
echo "  Buyers each : ${BUYERS_PER_EVENT}   (total purchases: ${TOTAL_PURCHASES})"
echo "  Network     : ${NETWORK}"
echo "  Contract    : ${CONTRACT_ID}"
echo "========================================================"
echo ""

# ── helpers ──────────────────────────────────────────────────────────────────

elapsed() {
    local start=$1
    local end
    end=$(date +%s%N)
    echo "$(( (end - start) / 1000000 ))ms"
}

soroban_invoke() {
    soroban contract invoke \
        --network "${NETWORK}" \
        --id "${CONTRACT_ID}" \
        "$@"
}

# ── phase 1: create organizer identities ─────────────────────────────────────

echo "[phase 1] generating ${ORGANIZER_COUNT} organizer identities..."
ORGANIZER_IDS=()
for i in $(seq 1 "${ORGANIZER_COUNT}"); do
    name="load-org-${i}"
    soroban keys generate --network "${NETWORK}" "${name}" 2>/dev/null || true
    addr=$(soroban keys address "${name}")
    ORGANIZER_IDS+=("${addr}")
    # Fund identity on testnet via friendbot
    if [[ "${NETWORK}" == "testnet" ]]; then
        curl -sS "https://friendbot.stellar.org?addr=${addr}" -o /dev/null || true
    fi
done
echo "  done."
echo ""

# ── phase 2: create events ────────────────────────────────────────────────────

echo "[phase 2] creating ${TOTAL_EVENTS} events..."
t_start=$(date +%s%N)

EVENT_IDS=()
for i in $(seq 1 "${ORGANIZER_COUNT}"); do
    org_name="load-org-${i}"
    org_addr="${ORGANIZER_IDS[$(( i - 1 ))]}"
    for j in $(seq 1 "${EVENTS_PER_ORGANIZER}"); do
        event_id=$(soroban_invoke \
            --source "${org_name}" \
            -- create_event \
            --organizer "${org_addr}" \
            --name "LoadEvent-${i}-${j}" \
            --description "Load test event ${i}-${j}" \
            --venue "Virtual" \
            --date_unix 1800000000 \
            --funding_goal 100000000 \
            --tiers '[{"name":"General","price":10000000,"supply_cap":1000}]')
        EVENT_IDS+=("${event_id}")
    done
done

t_create=$(elapsed "${t_start}")
echo "  created ${TOTAL_EVENTS} events in ${t_create}"
create_tps=$(( TOTAL_EVENTS * 1000 / $(echo "${t_create}" | tr -d 'ms') ))
echo "  throughput: ~${create_tps} events/s"
echo ""

# ── phase 3: buy tickets ──────────────────────────────────────────────────────

echo "[phase 3] purchasing ${TOTAL_PURCHASES} tickets..."
t_start=$(date +%s%N)

for event_id in "${EVENT_IDS[@]}"; do
    for b in $(seq 1 "${BUYERS_PER_EVENT}"); do
        buyer_name="load-buyer-${b}"
        soroban keys generate --network "${NETWORK}" "${buyer_name}" 2>/dev/null || true
        buyer_addr=$(soroban keys address "${buyer_name}")
        if [[ "${NETWORK}" == "testnet" ]]; then
            curl -sS "https://friendbot.stellar.org?addr=${buyer_addr}" -o /dev/null || true
        fi
        soroban_invoke \
            --source "${buyer_name}" \
            -- buy_ticket \
            --buyer "${buyer_addr}" \
            --event_id "${event_id}" \
            --tier_index 0 \
            > /dev/null
    done
done

t_buy=$(elapsed "${t_start}")
echo "  purchased ${TOTAL_PURCHASES} tickets in ${t_buy}"
buy_tps=$(( TOTAL_PURCHASES * 1000 / $(echo "${t_buy}" | tr -d 'ms') ))
echo "  throughput: ~${buy_tps} tickets/s"
echo ""

# ── phase 4: query events by organizer ───────────────────────────────────────

echo "[phase 4] querying get_events_by_organizer for all ${ORGANIZER_COUNT} organizers..."
t_start=$(date +%s%N)

for i in $(seq 1 "${ORGANIZER_COUNT}"); do
    org_addr="${ORGANIZER_IDS[$(( i - 1 ))]}"
    soroban_invoke \
        --source "${ADMIN_IDENTITY}" \
        -- get_events_by_organizer \
        --organizer "${org_addr}" \
        > /dev/null
done

t_query=$(elapsed "${t_start}")
p50=$(( $(echo "${t_query}" | tr -d 'ms') / ORGANIZER_COUNT ))
echo "  queried ${ORGANIZER_COUNT} organizers in ${t_query}"
echo "  p50 latency per query: ~${p50}ms"
echo ""

# ── phase 5: get_event_summary spot-checks ────────────────────────────────────

echo "[phase 5] get_event_summary on ${#EVENT_IDS[@]} events..."
t_start=$(date +%s%N)

for event_id in "${EVENT_IDS[@]}"; do
    soroban_invoke \
        --source "${ADMIN_IDENTITY}" \
        -- get_event_summary \
        --event_id "${event_id}" \
        > /dev/null
done

t_summary=$(elapsed "${t_start}")
p50_summary=$(( $(echo "${t_summary}" | tr -d 'ms') / ${#EVENT_IDS[@]} ))
echo "  read ${#EVENT_IDS[@]} summaries in ${t_summary}"
echo "  p50 latency per summary: ~${p50_summary}ms"
echo ""

# ── final report ─────────────────────────────────────────────────────────────

echo "========================================================"
echo " Results"
echo "  Event creation  : ${t_create}  (~${create_tps} events/s)"
echo "  Ticket purchase : ${t_buy}  (~${buy_tps} tickets/s)"
echo "  Organizer query : ${t_query} total, p50 ~${p50}ms"
echo "  Summary query   : ${t_summary} total, p50 ~${p50_summary}ms"
echo ""
echo " Parameters"
echo "  Organizers: ${ORGANIZER_COUNT}, Events: ${TOTAL_EVENTS}, Purchases: ${TOTAL_PURCHASES}"
echo "========================================================"
