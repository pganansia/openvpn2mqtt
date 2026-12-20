#!/bin/bash
##################################################################
# openvpn2mqtt : publie l'état des clients d'un serveur OpenVPN
# sur un broker MQTT, avec la découverte automatique de
# Home Assistant.
#
# Les informations proviennent du fichier d'état d'OpenVPN
# (directive « status ... » avec « status-version 2 »), lu en
# lecture seule : le conteneur n'a besoin d'aucun privilège.
##################################################################
set -o pipefail

##################################################################
# Variables d'environnement et valeurs par défaut
##################################################################
STATUS_FILE="${STATUS_FILE:-/status/openvpn-status.log}"
# Liste des clients écrite par openvpn-server (nom, état, expiration) :
# les clients révoqués, expirés ou inconnus sont retirés de Home Assistant.
# Absente ou vide (CLIENTS_FILE=""), les clients ne sont jamais retirés.
CLIENTS_FILE="${CLIENTS_FILE-/status/clients.list}"
# Nom de l'appareil dans Home Assistant
OVPN_NAME="${OVPN_NAME:-OpenVPN}"
# Clients connus, affichés même avant leur première connexion, avec un nom
# d'affichage facultatif : "phone=Téléphone,laptop=PC portable" ou "phone,laptop"
# (le nom avant « = » est celui du certificat du client)
OVPN_CLIENTS="${OVPN_CLIENTS:-}"
# Intervalle entre deux lectures (secondes)
INTERVAL="${INTERVAL:-30}"
# Âge maximal du fichier d'état avant de considérer OpenVPN arrêté
STATUS_MAX_AGE="${STATUS_MAX_AGE:-60}"
MQTT_HOST="${MQTT_HOST:-localhost}"
MQTT_PORT="${MQTT_PORT:-1883}"
MQTT_ID="${MQTT_ID:-openvpn2mqtt}"
MQTT_TOPIC="${MQTT_TOPIC:-openvpn}"
MQTT_OPTIONS="${MQTT_OPTIONS:--r}"
HA_DISCOVERY="${HA_DISCOVERY:-true}"
HA_DISCOVERY_PREFIX="${HA_DISCOVERY_PREFIX:-homeassistant}"
# Republication périodique de la découverte (secondes)
DISCOVERY_REFRESH="${DISCOVERY_REFRESH:-3600}"
HEARTBEAT="${HEARTBEAT:-/run/openvpn2mqtt/heartbeat}"

# Valeurs numériques invalides -> valeurs par défaut
[[ "${INTERVAL}" =~ ^[1-9][0-9]*$ ]] || INTERVAL=30
[[ "${STATUS_MAX_AGE}" =~ ^[1-9][0-9]*$ ]] || STATUS_MAX_AGE=60
[[ "${DISCOVERY_REFRESH}" =~ ^[1-9][0-9]*$ ]] || DISCOVERY_REFRESH=3600
# Les capteurs deviennent « indisponibles » si plus rien n'est publié
EXPIRE_AFTER=$(( INTERVAL * 5 ))

log() {
    echo "$(date -Iseconds) $*"
}

# Identifiant utilisable dans les topics : "PC Portable" -> "pc_portable"
slug() {
    local s="${1,,}"
    echo "${s//[^a-z0-9]/_}"
}

##################################################################
# Contrôle de santé (HEALTHCHECK du Dockerfile) : le conteneur est
# sain si la dernière publication date de moins de 3 intervalles
##################################################################
if [[ "${1:-}" == "--healthcheck" ]]; then
    [[ -f "${HEARTBEAT}" ]] || exit 1
    last="$(cat "${HEARTBEAT}")"
    [[ "${last}" =~ ^[0-9]+$ ]] || exit 1
    (( $(date +%s) - last < 3 * INTERVAL + 30 ))
    exit $?
fi

##################################################################
# Publication MQTT : publish <topic> <message> [options en plus]
# Hôte, port et identifiants sont lus par mosquitto_pub dans son
# fichier d'options, préparé par entrypoint.sh.
##################################################################
publish() {
    local args=(-i "${MQTT_ID}" -t "$1" -m "$2")
    # MQTT_OPTIONS est volontairement découpé en plusieurs options (ex. "-r -q 1")
    # shellcheck disable=SC2206
    args+=(${MQTT_OPTIONS})
    args+=("${@:3}")
    if ! mosquitto_pub "${args[@]}"; then
        log "MQTT publish failed for topic $1"
        return 1
    fi
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    echo "${s%"${s##*[![:space:]]}"}"
}

##################################################################
# Clients connus. KNOWN : identifiant -> nom affiché dans Home Assistant
# - avec la liste des clients (CLIENTS_FILE) : les clients valides,
#   même jamais connectés ; les autres sont retirés de Home Assistant ;
# - sans cette liste : ceux de OVPN_CLIENTS, puis ceux qui se connectent.
# LABEL : noms d'affichage donnés par OVPN_CLIENTS
##################################################################
declare -A KNOWN=() LABEL=() LAST_SEEN=() PREVIOUS=() DISCOVERED=() VALID=() WARNED=()
CLIENTS_OK=0
CLIENTS_STATE=""
IFS=',' read -r -a entries <<< "${OVPN_CLIENTS}"
for entry in "${entries[@]}"; do
    entry="$(trim "${entry}")"
    [[ -n "${entry}" ]] || continue
    if [[ "${entry}" == *=* ]]; then
        LABEL["$(slug "$(trim "${entry%%=*}")")"]="$(trim "${entry#*=}")"
    else
        LABEL["$(slug "${entry}")"]="${entry}"
    fi
done
for id in "${!LABEL[@]}"; do
    KNOWN["${id}"]="${LABEL[${id}]}"
done

##################################################################
# Découverte automatique Home Assistant
##################################################################
DEVICE_ID="openvpn2mqtt_$(slug "${OVPN_NAME}")"
DEVICE="$(jq -nc --arg id "${DEVICE_ID}" --arg name "${OVPN_NAME}" \
    '{identifiers: [$id], name: $name, manufacturer: "OpenVPN", model: "openvpn2mqtt"}')"
LAST_DISCOVERY=0

publish_discovery_global() {
    publish "${HA_DISCOVERY_PREFIX}/sensor/${DEVICE_ID}_connected/config" "$(jq -nc \
        --arg uid "${DEVICE_ID}_connected" --arg topic "${MQTT_TOPIC}" --argjson dev "${DEVICE}" \
        '{name: "Connected clients", unique_id: $uid, state_topic: ($topic + "/connected"),
          state_class: "measurement", icon: "mdi:vpn", device: $dev}')" -r
}

# publish_discovery_client <id> <nom>
publish_discovery_client() {
    local uid="${DEVICE_ID}_$1"
    local base="${MQTT_TOPIC}/$1"
    publish "${HA_DISCOVERY_PREFIX}/binary_sensor/${uid}/config" "$(jq -nc \
        --arg name "$2" --arg uid "${uid}" --arg base "${base}" \
        --argjson dev "${DEVICE}" --argjson exp "${EXPIRE_AFTER}" \
        '{name: $name, unique_id: $uid, state_topic: ($base + "/state"),
          json_attributes_topic: ($base + "/attributes"),
          device_class: "connectivity", expire_after: $exp, device: $dev}')" -r
    publish "${HA_DISCOVERY_PREFIX}/sensor/${uid}_last_connection/config" "$(jq -nc \
        --arg name "$2 last connection" --arg uid "${uid}_last_connection" --arg base "${base}" \
        --argjson dev "${DEVICE}" \
        '{name: $name, unique_id: $uid, state_topic: ($base + "/last_connection"),
          device_class: "timestamp", icon: "mdi:account-clock", device: $dev}')" -r
}

##################################################################
# Lecture de la liste des clients (CLIENTS_FILE) :
#   <nom> TAB <valid|revoked|expired> TAB <expiration ISO 8601 UTC>
# Remplit VALID (identifiant -> nom du certificat) avec les clients
# valides et non expirés. CLIENTS_OK=1 si la liste a pu être lue.
##################################################################
load_clients() {
    local name state expires now ok=0
    VALID=()
    if [[ -z "${CLIENTS_FILE}" || ! -r "${CLIENTS_FILE}" ]]; then
        CLIENTS_OK=0
    else
        now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        while IFS=$'\t' read -r name state expires; do
            [[ -n "${name}" && "${name}" != \#* ]] || continue
            # Même format de date des deux côtés : comparaison de chaînes
            if [[ "${state}" == "valid" && ( -z "${expires}" || "${expires}" > "${now}" ) ]]; then
                VALID["$(slug "${name}")"]="${name}"
            fi
        done < "${CLIENTS_FILE}" && ok=1
        CLIENTS_OK="${ok}"
    fi
    # Journal uniquement lors d'un changement
    if [[ "${CLIENTS_STATE}" != "${CLIENTS_OK}" ]]; then
        if (( CLIENTS_OK == 1 )); then
            log "Client list ${CLIENTS_FILE}: revoked, expired and unknown clients are removed"
        elif [[ -n "${CLIENTS_FILE}" ]]; then
            log "Client list ${CLIENTS_FILE} not found: clients are never removed"
        fi
        CLIENTS_STATE="${CLIENTS_OK}"
    fi
}

# Vide un topic retenu (message vide, retenu)
clear_topic() {
    if ! mosquitto_pub -i "${MQTT_ID}" -t "$1" -r -n; then
        log "MQTT publish failed for topic $1"
        return 1
    fi
}

##################################################################
# Retire un client : entités Home Assistant supprimées (configuration
# de découverte vide) et topics d'état vidés
##################################################################
remove_client() {
    local id="$1" uid="${DEVICE_ID}_$1" failed=0 topic
    if [[ "${HA_DISCOVERY}" == "true" ]]; then
        clear_topic "${HA_DISCOVERY_PREFIX}/binary_sensor/${uid}/config" || failed=1
        clear_topic "${HA_DISCOVERY_PREFIX}/sensor/${uid}_last_connection/config" || failed=1
    fi
    for topic in state attributes last_connection; do
        clear_topic "${MQTT_TOPIC}/${id}/${topic}" || failed=1
    done
    unset 'KNOWN[$id]' 'DISCOVERED[$id]' 'PREVIOUS[$id]' 'LAST_SEEN[$id]'
    return "${failed}"
}

##################################################################
# Entités orphelines : configurations de découverte retenues par le
# broker pour des clients qui ne sont plus valides (révoqués avant
# cette version, autorité de certification recréée, client renommé…)
##################################################################
remove_orphans() {
    local topic type object rest id
    local -A orphans=()
    # mosquitto_sub lit hôte, port et identifiants dans son fichier
    # d'options ; il s'arrête au bout de quelques secondes (-W)
    while IFS= read -r topic; do
        type="${topic#"${HA_DISCOVERY_PREFIX}"/}"
        object="${type#*/}"
        type="${type%%/*}"
        object="${object%/config}"
        [[ "${object}" == "${DEVICE_ID}"_* ]] || continue
        rest="${object#"${DEVICE_ID}"_}"
        if [[ "${type}" == "sensor" ]]; then
            [[ "${rest}" == *_last_connection ]] || continue
            id="${rest%_last_connection}"
        elif [[ "${type}" == "binary_sensor" ]]; then
            id="${rest}"
        else
            continue
        fi
        [[ -n "${VALID[${id}]:-}" ]] || orphans["${id}"]=1
    done < <(mosquitto_sub -i "${MQTT_ID}_cleanup" --retained-only -W 5 -F '%t' \
        -t "${HA_DISCOVERY_PREFIX}/binary_sensor/+/config" \
        -t "${HA_DISCOVERY_PREFIX}/sensor/+/config" 2> /dev/null)
    for id in "${!orphans[@]}"; do
        log "Removing ${id} from Home Assistant: no valid certificate"
        remove_client "${id}"
    done
}

##################################################################
# Lecture du fichier d'état (format « status-version 2 »)
# Remplit les tableaux C_* indexés par identifiant de client.
##################################################################
declare -A C_NAME=() C_REAL=() C_VIRT=() C_RX=() C_TX=() C_SINCE=() C_CIPHER=()
STATUS_ERROR=""

read_status() {
    local content line time_t now i id
    local -a fields header
    local -A col=()
    C_NAME=() C_REAL=() C_VIRT=() C_RX=() C_TX=() C_SINCE=() C_CIPHER=()
    STATUS_ERROR=""

    if [[ ! -r "${STATUS_FILE}" ]]; then
        STATUS_ERROR="cannot read ${STATUS_FILE}"
        return 1
    fi
    # Le fichier est réécrit toutes les quelques secondes : une lecture
    # pendant l'écriture est détectée par l'absence de la ligne END
    content="$(cat "${STATUS_FILE}")"
    if [[ "${content}" != *$'\nEND'* ]]; then
        sleep 1
        content="$(cat "${STATUS_FILE}")"
    fi
    if [[ "${content}" != *$'\nEND'* ]]; then
        STATUS_ERROR="status file is empty or incomplete (OpenVPN not started?)"
        return 1
    fi

    # Fraîcheur : un fichier qui n'est plus mis à jour signifie
    # qu'OpenVPN est arrêté
    time_t="$(grep -m1 '^TIME,' <<< "${content}" | cut -d, -f3)"
    now="$(date +%s)"
    if [[ ! "${time_t}" =~ ^[0-9]+$ ]]; then
        STATUS_ERROR="unsupported status file format (use 'status-version 2')"
        return 1
    fi
    if (( now - time_t > STATUS_MAX_AGE )); then
        STATUS_ERROR="status file not updated for $(( now - time_t )) s (OpenVPN stopped?)"
        return 1
    fi

    # Colonnes repérées par leur nom dans l'en-tête : indépendant de
    # l'ordre ou des colonnes ajoutées par les versions d'OpenVPN
    IFS=',' read -r -a header <<< "$(grep -m1 '^HEADER,CLIENT_LIST,' <<< "${content}")"
    for i in "${!header[@]}"; do
        col["${header[i]}"]=$(( i - 1 ))
    done
    if [[ -z "${col[Common Name]:-}" ]]; then
        STATUS_ERROR="unsupported status file format (use 'status-version 2')"
        return 1
    fi

    while IFS= read -r line; do
        IFS=',' read -r -a fields <<< "${line}"
        [[ -n "${fields[${col[Common Name]}]:-}" ]] || continue
        id="$(slug "${fields[${col[Common Name]}]}")"
        C_NAME["${id}"]="${fields[${col[Common Name]}]}"
        C_REAL["${id}"]="${fields[${col[Real Address]:-99}]:-}"
        C_VIRT["${id}"]="${fields[${col[Virtual Address]:-99}]:-}"
        C_RX["${id}"]="${fields[${col[Bytes Received]:-99}]:-0}"
        C_TX["${id}"]="${fields[${col[Bytes Sent]:-99}]:-0}"
        C_SINCE["${id}"]="${fields[${col[Connected Since (time_t)]:-99}]:-0}"
        C_CIPHER["${id}"]="${fields[${col[Data Channel Cipher]:-99}]:-}"
    done < <(grep '^CLIENT_LIST,' <<< "${content}")
    return 0
}

# Date ISO 8601 (UTC) à partir d'un horodatage Unix
iso_date() {
    jq -nr --argjson t "$1" '$t | todate'
}

##################################################################
# Un cycle de lecture et de publication
##################################################################
run_once() {
    local now id name base state attributes since connected=0 failed=0
    now="$(date +%s)"

    if ! read_status; then
        log "Error: ${STATUS_ERROR}"
        publish "${MQTT_TOPIC}/status" "error" || failed=1
        publish "${MQTT_TOPIC}/error" "${STATUS_ERROR}" || failed=1
        (( failed == 0 )) && echo "${now}" > "${HEARTBEAT}"
        return 1
    fi

    # Republication périodique de la découverte, et recherche des
    # entités orphelines au même rythme
    local refresh=0
    if [[ "${HA_DISCOVERY}" == "true" ]] && (( now - LAST_DISCOVERY >= DISCOVERY_REFRESH )); then
        DISCOVERED=()
        publish_discovery_global || failed=1
        LAST_DISCOVERY="${now}"
        refresh=1
    fi

    load_clients
    if (( CLIENTS_OK == 1 )); then
        # Clients qui ne sont plus valides (révoqués, expirés, absents)
        for id in "${!KNOWN[@]}"; do
            if [[ -z "${VALID[${id}]:-}" ]]; then
                if [[ -n "${LABEL[${id}]:-}" && -z "${DISCOVERED[${id}]:-}" ]]; then
                    log "Removing ${KNOWN[${id}]}: listed in OVPN_CLIENTS but no valid certificate (remove it from OVPN_CLIENTS)"
                else
                    log "Removing ${KNOWN[${id}]}: no valid certificate"
                fi
                remove_client "${id}" || failed=1
            fi
        done
        # Clients valides, même jamais connectés
        for id in "${!VALID[@]}"; do
            [[ -n "${KNOWN[${id}]:-}" ]] || KNOWN["${id}"]="${LABEL[${id}]:-${VALID[${id}]}}"
        done
        # Client révoqué encore connecté (connexion ouverte avant la révocation)
        for id in "${!C_NAME[@]}"; do
            if [[ -z "${VALID[${id}]:-}" && -z "${WARNED[${id}]:-}" ]]; then
                log "Warning: ${C_NAME[${id}]} is connected without a valid certificate (restart OpenVPN to disconnect it)"
                WARNED["${id}"]=1
            fi
        done
        if (( refresh == 1 )); then
            remove_orphans
        fi
    else
        # Nouveaux clients rencontrés, nommés d'après leur certificat
        for id in "${!C_NAME[@]}"; do
            [[ -n "${KNOWN[${id}]:-}" ]] || KNOWN["${id}"]="${C_NAME[${id}]}"
        done
    fi

    for id in "${!KNOWN[@]}"; do
        name="${KNOWN[${id}]}"
        base="${MQTT_TOPIC}/${id}"

        if [[ "${HA_DISCOVERY}" == "true" && -z "${DISCOVERED[${id}]:-}" ]]; then
            publish_discovery_client "${id}" "${name}" || failed=1
            DISCOVERED["${id}"]=1
        fi

        if [[ -n "${C_NAME[${id}]:-}" ]]; then
            state="ON"
            connected=$(( connected + 1 ))
            LAST_SEEN["${id}"]="${now}"
            since=""
            [[ "${C_SINCE[${id}]}" =~ ^[1-9][0-9]*$ ]] && since="$(iso_date "${C_SINCE[${id}]}")"
            attributes="$(jq -nc --arg real "${C_REAL[${id}]}" --arg virt "${C_VIRT[${id}]}" \
                --arg since "${since}" --arg cipher "${C_CIPHER[${id}]}" \
                --argjson rx "${C_RX[${id}]:-0}" --argjson tx "${C_TX[${id}]:-0}" \
                '{real_address: $real, virtual_address: $virt, connected_since: $since,
                  received_bytes: $rx, sent_bytes: $tx, cipher: $cipher}')"
            if [[ -n "${since}" ]]; then
                publish "${base}/last_connection" "${since}" || failed=1
            fi
        else
            state="OFF"
            attributes="$(jq -nc --arg seen "$( [[ -n "${LAST_SEEN[${id}]:-}" ]] && iso_date "${LAST_SEEN[${id}]}")" \
                '{last_seen: $seen}')"
        fi
        publish "${base}/attributes" "${attributes}" || failed=1
        publish "${base}/state" "${state}" || failed=1

        # Journal uniquement lors d'un changement d'état
        if [[ "${PREVIOUS[${id}]:-}" != "${state}" ]]; then
            if [[ "${state}" == "ON" ]]; then
                log "${name} connected from ${C_REAL[${id}]:-unknown} (${C_VIRT[${id}]:-})"
            elif [[ -n "${PREVIOUS[${id}]:-}" ]]; then
                log "${name} disconnected"
            else
                log "${name} not connected"
            fi
            PREVIOUS["${id}"]="${state}"
        fi
    done

    publish "${MQTT_TOPIC}/connected" "${connected}" || failed=1
    publish "${MQTT_TOPIC}/status" "ok" || failed=1
    publish "${MQTT_TOPIC}/error" "" || failed=1
    publish "${MQTT_TOPIC}/last_run" "$(date -Iseconds)" || failed=1

    if (( failed == 0 )); then
        echo "${now}" > "${HEARTBEAT}"
    fi
    return "${failed}"
}

##################################################################
# Boucle principale (arrêt immédiat sur « docker stop »)
##################################################################
trap 'log "Stopping openvpn2mqtt"; exit 0' TERM INT

log "Starting openvpn2mqtt: ${STATUS_FILE}, every ${INTERVAL} s"
log "Sending to ${MQTT_HOST}:${MQTT_PORT} as clientID ${MQTT_ID}, topic ${MQTT_TOPIC}, options ${MQTT_OPTIONS}"
while true; do
    run_once
    sleep "${INTERVAL}" &
    wait $!
done
