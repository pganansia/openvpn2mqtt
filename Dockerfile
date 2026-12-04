# syntax=docker/dockerfile:1
FROM alpine:3.24.4

ENV TZ=Europe/Paris

# Les labels de version et de date sont ajoutés par docker/metadata-action
LABEL org.opencontainers.image.authors="Pierre Ganansia" \
      org.opencontainers.image.title="openvpn2mqtt" \
      org.opencontainers.image.description="OpenVPN clients status through MQTT for Home Assistant" \
      org.opencontainers.image.url="https://github.com/pganansia/openvpn2mqtt" \
      org.opencontainers.image.source="https://github.com/pganansia/openvpn2mqtt" \
      org.opencontainers.image.licenses="Apache-2.0"

# Mise à jour des paquets de l'image de base : intègre les correctifs de
# sécurité publiés par Alpine depuis la création de l'étiquette alpine:3.24.x
# hadolint ignore=DL3017,DL3018
RUN apk upgrade --no-cache \
    && apk add --no-cache bash jq mosquitto-clients tzdata \
    && mkdir -p /run/openvpn2mqtt \
    && chown nobody:nobody /run/openvpn2mqtt

COPY --chmod=755 openvpn2mqtt.sh /app/openvpn2mqtt.sh
COPY --chmod=755 entrypoint.sh /entrypoint.sh

# Aucun privilège nécessaire : le fichier d'état est simplement lu
USER 65534:65534

# Le conteneur est sain tant que les cycles de publication réussissent
HEALTHCHECK --interval=2m --timeout=10s CMD ["/app/openvpn2mqtt.sh", "--healthcheck"]

ENTRYPOINT ["/entrypoint.sh"]
