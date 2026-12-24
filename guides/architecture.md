# Architecture

Espex is an ESPHome Native API server library for Elixir. It implements
the wire protocol, transport encryption, and connection lifecycle that an
ESPHome client (such as Home Assistant) speaks, and exposes a small set
of behaviours that let your application plug in hardware or virtual
entities. Espex itself does not talk to hardware — that's what the
adapter behaviours are for.

## Supervision tree

`Espex.Supervisor` starts a `:rest_for_one` supervision chain:

1. **`Registry`** (`:duplicate` keys, named per server instance) — every
   accepted connection handler registers itself here so `Espex.push_state/2`
   can fan broadcasts out to subscribers.
2. **`Espex.Server`** — a GenServer holding the stable cross-connection
   state (device config, adapter modules) and the two ownership tables
   that must be visible across connections: which connection holds each
   BLE peripheral address, and which connection owns each serial proxy
   instance (API 1.17's single-owner rule — the connection that
   SUBSCRIBEd). A connection claims and releases through `Espex.Server`
   calls; the Server keeps one monitor per connection pid, shared by
   both kinds, and sweeps everything that pid owned on `DOWN` so a crash
   before `cleanup/1` still frees the resources. Short-lived
   per-connection state does not live here; see below.
3. **`ThousandIsland`** — TCP acceptor pool that spawns an
   `Espex.Connection` handler process per client.
4. **`Espex.Mdns.Advertiser`** — optional. Started only if you pass the
   `:mdns` option to `Espex.start_link/1`. It waits for the TCP listener
   to bind (so ephemeral ports work) and then calls your mDNS adapter's
   `advertise/1`.

Because the strategy is `:rest_for_one`, if `Espex.Server` crashes, the
listener and advertiser restart behind it — live connections drop rather
than hold stale references to a replaced server pid.

## Connection and Dispatch

Every accepted TCP connection gets its own handler process. The handler
is intentionally thin — the functional-core / stateful-shell pattern:

- **`Espex.Connection`** (stateful) — buffers incoming bytes, decodes
  frames, interprets actions against this process's socket and the
  configured adapters. Owns everything that touches IO, pids, or
  adapter modules.
- **`Espex.Dispatch`** (pure) — takes the current per-connection state
  and an inbound protobuf message or adapter event, returns an updated
  state plus a list of *actions* describing what should happen next
  (`{:send, struct}`, `{:serial_open, instance, opts}`,
  `{:entity_command, cmd}`, and so on).

Adapter module calls that are just pure function calls on consumer
modules (e.g. `InfraredProxy.list_entities/0`) happen inline in
`Dispatch`. Anything that needs to touch the socket or cross a process
boundary — sending frames, opening ports, subscribing — is emitted as
an action so the handler owns those interactions exclusively. This
split keeps `Dispatch` easy to test with fake adapters and keeps the
handler free of branching on message type.

Acknowledgements whose status depends on an adapter call or on
cross-connection state — the serial CONFIGURE / SET_MODEM_PINS /
GET_MODEM_PINS / SET_MODE replies, the serial SUBSCRIBE / UNSUBSCRIBE
replies (which follow an ownership claim or release on `Espex.Server`),
and the Z-Wave SUBSCRIBE reply — follow the same split: `Dispatch`
exposes a pure builder (`serial_request_response/3`,
`serial_port_in_use_response/2`, `modem_pins_response/2`,
`zwave_request_response/2`) and the handler calls it with the result and
sends the frame. Refusals `Dispatch` can decide from per-connection state
alone (an unknown instance, a request from a non-owner) are emitted as
`{:send, _}` actions directly.

## Per-connection state

`Espex.ConnectionState` is built once at connection-accept time from
the stable `Espex.Server` state, then threaded through every
`Dispatch.handle_request/2` / `Dispatch.handle_event/2` call. It
contains only inert data — no pids, no process-level concerns.

Three lists are *snapshotted at accept time and frozen* for the
connection's lifetime:

- `serial_proxies` — from `SerialProxy.list_instances/0`
- `infrared_entities` — from `InfraredProxy.list_entities/0`
- `entities` — from `EntityProvider.list_entities/0`

This is a protocol requirement: ESPHome clients cache
`ListEntitiesRequest` / `DeviceInfoRequest` responses for the lifetime
of the connection. Silently changing them mid-connection desyncs the
client. If you need to advertise new entities, the client must
reconnect to pick them up — `Espex.disconnect_clients/1` asks it to
(see [Runtime reconfiguration](#runtime-reconfiguration)).

## Wire protocol

Two framing layers live on the same TCP byte stream, selected at
connection start based on whether `DeviceConfig.psk` is set.

### Plaintext framing

When no PSK is configured, each message is wrapped as:

- `0x00` indicator byte
- VarInt — payload size (protobuf bytes only)
- VarInt — message type id
- Protobuf-encoded payload

VarInt encoding follows the standard protobuf convention (MSB is a
continuation bit; 7 data bits per byte; little-endian).

### Noise-encrypted framing

When `DeviceConfig.psk` is set, Espex expects
`Noise_NNpsk0_25519_ChaChaPoly_SHA256`. The handshake runs at
connection start. If it fails, or the client sends plaintext bytes
to an encrypted server, the connection is dropped after sending a
protocol-level "encryption required" rejection frame (which is how
Home Assistant's config flow discovers that it needs to prompt the
user for the key).

Post-handshake, two layers of framing are in use:

1. **Outer frame** — `0x01` preamble byte + big-endian `u16` length
   + raw payload. This wraps both handshake messages and post-handshake
   encrypted transport frames.
2. **Inner frame** (post-handshake only) — after decrypting an outer
   frame's payload, the result is `<type:be16><length:be16><payload>`
   where `length` is defined but ignored by the receiver (the actual
   payload length is used instead).

The encrypted transport fully replaces the varint-based plaintext
framing once the handshake completes — every subsequent inbound and
outbound protobuf message flows through the outer+inner path.

### Runtime PSK provisioning and rotation

Home Assistant can set the Noise key at runtime with
`NoiseEncryptionSetKeyRequest` (msg 124), and Espex supports both the
keyless bootstrap and the encrypted rotation:

- **Bootstrap over plaintext.** A keyless node with
  `DeviceConfig.accepts_key_provisioning == true` advertises
  `api_encryption_supported: true` (the signal HA uses to offer
  provisioning) and accepts a SetKey over the plaintext channel. This
  is strictly opt-in (default `false`) because the first key crosses the
  wire in plaintext — acceptable only on a trusted LAN.
- **Rotation over the encrypted channel.** A node that already has a PSK
  accepts a SetKey over its authenticated `{:active, _, _}` channel
  unconditionally — no flag required.

`Espex.Dispatch` is the pure decision point: it validates the 32-byte
length and the transport/opt-in gate, emitting a `{:set_psk, key}`
action only when allowed (otherwise a `success: false` response). The
effectful half lives in `Espex.Connection.interpret_action/3`: it calls
the configured `Espex.PskStore` (if any), then `Espex.Server.update_psk/2`
to swap the key in the cross-connection `device_config`, and replies
`NoiseEncryptionSetKeyResponse{success: true}`. A store failure aborts
the update and replies `success: false`, so a key is never adopted that
couldn't be persisted.

Because each connection copies the PSK from `Espex.Server` at accept
time (see ["Per-connection state"](#module-per-connection-state)), a new
key takes effect on the **next** connection; the live connection keeps
its own cipher state and is untouched. HA reconnects automatically after
a successful SetKey, picking up the new key on the fresh handshake.

## `push_state/2` fan-out

When your application wants to push a state update to every currently
connected client, call `Espex.push_state/2` with any
`%Espex.Proto.*StateResponse{}` struct:

```elixir
Espex.push_state(server_name, %Espex.Proto.SensorStateResponse{
  key: 1003,
  state: 21.5,
  missing_state: false
})
```

Under the hood:

1. Each `Espex.Connection` handler registers with the Registry under
   the `:subscribers` key at accept time.
2. `push_state/2` does a `Registry.dispatch/3` that sends
   `{:espex_state_update, struct}` to every registered pid.
3. Each connection's `handle_info/2` hands the event to
   `Dispatch.handle_event/2`, which returns a `{:send, struct}` action.
4. The handler encodes the protobuf and writes it to the socket.

With no subscribers the dispatch is a silent no-op. Clients that
subscribed via `SubscribeStatesRequest` see the update; others ignore
unknown keys.

## Runtime reconfiguration

Two calls let a host change what it advertises without restarting the
Espex tree:

```elixir
:ok = Espex.update_device_config(server_name, friendly_name: "Garage Bridge")
:ok = Espex.disconnect_clients(server_name)
```

`Espex.update_device_config/2` replaces the `%DeviceConfig{}` held by
`Espex.Server` (a keyword list merges, so a runtime-provisioned PSK
survives; a struct replaces). Nothing live changes: each connection
copied the config at accept, so the new one is seen by the *next*
connection. `Espex.disconnect_clients/1` then uses the same
`:subscribers` fan-out as `push_state/2` to send `:espex_disconnect`
to every connection. Each one:

1. Sends `DisconnectRequest` — the message ESPHome firmware sends before
   a reboot or OTA — and marks itself `disconnecting`. A connection that
   never completed hello is closed outright instead.
2. Closes the socket on the client's `DisconnectResponse`, or after
   `disconnect_grace_ms` (default 2 s) if none arrives. The protocol
   requires the wait: *"Do not close the connection before the
   acknowledgement arrives."*

Home Assistant records the disconnect as *expected*, reconnects about
five seconds later without backoff, and re-reads `DeviceInfo` and the
entity list, adding and removing entities to match. Call update first,
then disconnect: the update is a synchronous call, so the new config is
in place before any client can reconnect.

`Espex.update_adapters/2` works the same way for the adapter modules:
the change lands in `Espex.Server`, and the next accepted connection
captures the new map along with everything derived from it (entity and
serial-instance lists, the Bluetooth / Z-Wave feature flags in
`DeviceInfo`). Disabling a feature is passing `nil` for its key.

What does **not** change: the TCP listener keeps its port, and an mDNS
advertiser keeps the `name` / `mac_address` it captured at start —
restart the supervisor to re-advertise.

## Configuration

Pass options to `Espex.start_link/1` (or `Espex.Supervisor.start_link/1`):

| Option | Default | Purpose |
|--------|---------|---------|
| `:device_config` | `DeviceConfig.new()` | Either a keyword list passed to `DeviceConfig.new/1` or a pre-built `%DeviceConfig{}` |
| `:port` | from `device_config.port` (6053) | TCP listen port; pass `0` for an ephemeral port and read the bound port with `Espex.Supervisor.bound_port/1` |
| `:name` | `Espex.Supervisor` | Registered name for the supervisor |
| `:server_name` | `Espex.Server` | Registered name for `Espex.Server` — pass this same value to `Espex.push_state/2` |
| `:num_acceptors` | `10` | ThousandIsland acceptor pool size |
| `:serial_proxy` | — | Module implementing `Espex.SerialProxy` |
| `:zwave_proxy` | — | Module implementing `Espex.ZWaveProxy` |
| `:infrared_proxy` | — | Module implementing `Espex.InfraredProxy` |
| `:bluetooth_scanner` | — | Module implementing `Espex.BluetoothScanner` |
| `:bluetooth_proxy` | — | Module implementing `Espex.BluetoothProxy` |
| `:entity_provider` | — | Module implementing `Espex.EntityProvider` |
| `:psk_store` | — | Module implementing `Espex.PskStore` |
| `:connection_listener` | — | Module implementing `Espex.ConnectionListener` |
| `:sendspin` | — | Module implementing `Espex.Sendspin` |
| `:wizard` | — | Module implementing `Espex.Wizard` (OTP 28+) |
| `:mdns` | — | Module implementing `Espex.Mdns`, e.g. `Espex.Mdns.MdnsLite` |

Any adapter key you omit disables that feature.

## DeviceConfig

`Espex.DeviceConfig` holds the identity and capabilities advertised to
clients. `to_device_info_response/2` and
`to_device_capabilities_response/2` are both built from it on the same
connection, so the feature flags a pre-1.15 client reads from
`DeviceInfoResponse` and a newer client reads from
`DeviceCapabilitiesResponse` never disagree. Construct one with
`DeviceConfig.new/1`:

```elixir
DeviceConfig.new(
  name: "my-device",
  friendly_name: "My Device",
  mac_address: "AA:BB:CC:DD:EE:FF",
  project_name: "mycompany.widget",
  project_version: "1.0.0",
  devices: [
    DeviceConfig.Device.new(id: 1, name: "Sensor Pod"),
    DeviceConfig.Device.new(id: 2, name: "Zone 1", relation: :child)
  ],
  psk: "foIclFXDcBlfzi9oQNegJz/uRG/sgdIc956pX+GrC+A="
)
```

Most fields are optional. The ones that matter most:

- `name` — required; the ESPHome device name (hostname-style, no
  spaces).
- `friendly_name` — display name shown in Home Assistant.
- `mac_address` — falls back to a deterministic hash of `name` if
  omitted.
- `devices` — list of `Espex.DeviceConfig.Device` structs for sub-devices;
  entities can reference `device_id` to group themselves under one, and
  `relation` says whether it is a separate device or part of this node.
- `psk` — pre-shared key for Noise encryption. Accepts either a raw
  32-byte binary or a 44-character base64 string (the format that
  appears in ESPHome YAML).
- `accepts_key_provisioning` — opt-in (default `false`) that lets a
  keyless node accept a runtime PSK over plaintext; see ["Runtime PSK
  provisioning and rotation"](#module-runtime-psk-provisioning-and-rotation).

`DeviceConfig.encrypted?/1` returns whether a PSK is set. The handler
uses this to decide between plaintext and Noise transport at
connection start.
