# openvpn2mqtt

Alpine-based docker to push the status of the clients of an OpenVPN server to
a MQTT server, with Home Assistant MQTT discovery.

For each client, the container publishes whether it is connected, its remote
and virtual addresses, the date of its connection and the amount of data
exchanged. Home Assistant automatically creates a device with one connectivity
sensor per client. Revoked, expired and unknown clients are removed from Home
Assistant.

## How it works

The container reads the status file written by the OpenVPN server. It needs
no privilege at all: it runs as `nobody`, with a read-only file system and the
status directory mounted read-only. It works with any OpenVPN community server,
for instance [openvpn-server](https://github.com/pganansia/openvpn-server).

The server configuration must contain:

    status /path/to/openvpn-status.log 10
    status-version 2

The file must be readable by the user `nobody` (uid 65534): openvpn-server
prepares it accordingly.

Clients are identified by the name (Common Name) of their certificate.

### Client list

[openvpn-server](https://github.com/pganansia/openvpn-server) (version 1.2.0
or later) also writes `clients.list` in the status directory: the name, the
state (`valid`, `revoked` or `expired`) and the expiration date of each
certificate. It contains no secret. When this file is present:

- every valid client is shown in Home Assistant, even before its first connection;
- a client that is revoked, expired or no longer listed is removed from Home
  Assistant (its entities are deleted) within one interval, without restarting
  the container, and its MQTT topics are cleared;
- once an hour (`DISCOVERY_REFRESH`) and at startup, the entities left in the
  broker for clients that no longer have a valid certificate are removed too
  (clients revoked with an earlier version, new certificate authority, renamed
  client…);
- a revoked client that is still connected (connection opened before the
  revocation) is reported in the log: restart OpenVPN to disconnect it.

Without this file (other OpenVPN servers, earlier versions of openvpn-server,
or `CLIENTS_FILE=''`), clients are never removed: the clients of
`OVPN_CLIENTS` are shown, then every client that connects.

## Environment Variables

    STATUS_FILE (Default '/status/openvpn-status.log')
    CLIENTS_FILE (Default '/status/clients.list' -> list of the clients written by openvpn-server;
                 '' -> clients are never removed)
    OVPN_NAME (Default 'OpenVPN' -> name of the Home Assistant device)
    OVPN_CLIENTS (Default '' -> display names of the clients; without client list,
                 also the clients shown before their first connection)
                 Format: 'certificate=Display name,...', for instance 'phone=Phone,laptop=Laptop'
                 or simply 'phone,laptop'
    INTERVAL (Default '30' -> status read and published every 30 seconds)
    STATUS_MAX_AGE (Default '60' -> error when the status file is older, OpenVPN stopped)
    MQTT_HOST (Default 'localhost')
    MQTT_PORT (Default '1883')
    MQTT_ID (Default 'openvpn2mqtt')
    MQTT_TOPIC (Default 'openvpn')
    MQTT_OPTIONS (Default '-r')
    MQTT_USER (Default '' -> no authentication)
    MQTT_PASS (Default '')
    HA_DISCOVERY (Default 'true')
    HA_DISCOVERY_PREFIX (Default 'homeassistant')
    DISCOVERY_REFRESH (Default '3600' -> discovery messages published again every hour)
    TZ (Default 'Europe/Paris')

With the client list, `OVPN_CLIENTS` only gives display names: valid clients
missing from it are shown with the name of their certificate, and listed
clients without a valid certificate are removed (remove them from
`OVPN_CLIENTS`). Without the client list, clients missing from `OVPN_CLIENTS`
are added as soon as they connect, but are forgotten when the container
restarts: list all your clients in `OVPN_CLIENTS`.

The MQTT credentials are written at startup into the `mosquitto_pub` options
file, readable by its owner only, so that they do not appear in the process
list. For this reason, `MQTT_USER` and `MQTT_PASS` must not contain spaces.

## MQTT topics

Clients are identified by the name of their certificate, in lower case, with
any character other than a letter or a digit replaced by `_`.
All topics are published under `MQTT_TOPIC` (default `openvpn`):

    <client>/state            'ON' (connected) or 'OFF'
    <client>/last_connection  start of the latest connection (ISO 8601, UTC)
    <client>/attributes       JSON: real_address, virtual_address, connected_since,
                              received_bytes, sent_bytes, cipher (connected)
                              or last_seen (disconnected)
    connected                 number of connected clients
    status                    'ok' or 'error'
    error                     error message ('' when the last cycle succeeded)
    last_run                  date of the last cycle

## Home Assistant

With `HA_DISCOVERY=true`, the following entities are created automatically in
a device named after `OVPN_NAME`:

- one connectivity binary sensor per client, with the attributes above;
- one timestamp sensor per client for the latest connection;
- one sensor with the number of connected clients.

The connectivity sensors become `unavailable` when no status has been received
for 5 intervals, for instance when the container is stopped or when the status
file cannot be read.

A removed client disappears from Home Assistant: its discovery messages are
replaced by empty retained messages, which deletes its entities. To find the
entities left by earlier versions, the container reads the retained discovery
messages (`<HA_DISCOVERY_PREFIX>/binary_sensor/+/config` and
`<HA_DISCOVERY_PREFIX>/sensor/+/config`) with `mosquitto_sub`, for 5 seconds:
if the broker uses access control lists, the MQTT user must be allowed to
subscribe to these topics, otherwise only the clients known by the container
are removed.

## Examples

#### docker-compose.yml

```
services:
  openvpn2mqtt:
    image: pganansia/openvpn2mqtt:latest
    container_name: openvpn2mqtt
    hostname: openvpn2mqtt
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    read_only: true
    tmpfs:
      - /run/openvpn2mqtt:uid=65534,gid=65534,mode=0700
    environment:
      - OVPN_NAME=OpenVPN
      - OVPN_CLIENTS=phone=Phone,laptop=Laptop
      - INTERVAL=30
      - MQTT_HOST=${MQTT_HOST}
      - MQTT_USER=${MQTT_USER}
      - MQTT_PASS=${MQTT_PASS}
      - MQTT_ID=openvpn2mqtt
      - MQTT_TOPIC=openvpn
      - MQTT_OPTIONS=-r
    volumes:
      # status/ of the openvpn-server volume: openvpn-status.log and clients.list
      - <path of the OpenVPN status directory>:/status:ro
    restart: unless-stopped
```

with a `.env` file next to `docker-compose.yml`:

```
MQTT_HOST=192.168.100.100
MQTT_USER=user_mqtt
MQTT_PASS=password_mqtt
```

The container uses the default bridge network: `MQTT_HOST` must be the address
of the broker on your network (not `127.0.0.1`).

## Releasing a new version

1. Merge the changes into `main` (the `CI` workflow must succeed).
2. Create a GitHub release with a tag in the `vX.Y.Z` format (for instance `v1.0.0`).
3. The `Release` workflow builds the image for `linux/amd64`, `linux/arm64` and
   `linux/arm/v7`, pushes it to Docker Hub and GitHub Container Registry with
   the tags `X.Y.Z`, `X.Y` and `latest`, and signs it.
