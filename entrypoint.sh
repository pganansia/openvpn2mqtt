#!/bin/bash
##################################################################
# Point d'entrée du conteneur : prépare le fichier d'options de
# mosquitto_pub, puis lance la boucle de publication.
# Le conteneur tourne en utilisateur « nobody », sans privilège.
##################################################################
set -e

STATUS_FILE="${STATUS_FILE:-/status/openvpn-status.log}"
RUN_DIR=/run/openvpn2mqtt
mkdir -p "${RUN_DIR}"

##################################################################
# Identifiants MQTT : écrits dans le fichier d'options lu
# automatiquement par mosquitto_pub ($XDG_CONFIG_HOME/mosquitto_pub),
# lisible par son seul propriétaire, pour qu'ils n'apparaissent pas
# dans la liste des processus.
##################################################################
umask 077
export XDG_CONFIG_HOME="${RUN_DIR}"
{
    echo "-h ${MQTT_HOST:-localhost}"
    echo "-p ${MQTT_PORT:-1883}"
    if [[ -n "${MQTT_USER:-}" ]]; then
        echo "-u ${MQTT_USER}"
    fi
    if [[ -n "${MQTT_PASS:-}" ]]; then
        echo "-P ${MQTT_PASS}"
    fi
} > "${RUN_DIR}/mosquitto_pub"
# Mêmes options pour mosquitto_sub (recherche des entités orphelines)
cp "${RUN_DIR}/mosquitto_pub" "${RUN_DIR}/mosquitto_sub"
unset MQTT_PASS

if [[ ! -r "${STATUS_FILE}" ]]; then
    echo "Cannot read ${STATUS_FILE}: check the volume of the OpenVPN status"
    echo "directory and the 'status' directive of the server. Retrying every cycle."
fi

exec /app/openvpn2mqtt.sh
