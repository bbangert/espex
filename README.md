# Espex

ESPHome Native API server library for Elixir.

Espex implements the [ESPHome Native API](https://esphome.io/components/api.html)
protocol over TCP, letting an Elixir application expose itself as an ESPHome
device to clients like Home Assistant. The protocol layer and connection
lifecycle live here; hardware is plugged in through behaviours.

## Status

Early extraction from [`universal_proxy`](https://github.com/bbangert/universal_proxy).
Still being tested and iterated on, this is not a final API.

## Documentation

Start here once you're ready to go beyond the quickstart below:

- [Architecture guide](guides/architecture.md) — supervision tree,
  the connection/dispatch split, wire protocol, encryption, and how
  `Espex.push_state/2` reaches connected clients.
- [Entity types guide](guides/entity_types.md) — cookbook for the
  common ESPHome entities (Switch, BinarySensor, Sensor, Button,
  Light, Cover, Climate) with proto structs and examples.
- API version guides — what each ESPHome API version added and how
  espex implements it: [1.15](guides/api/1.15.md),
  [1.16](guides/api/1.16.md), [1.17](guides/api/1.17.md),
  [1.18](guides/api/1.18.md), [1.19](guides/api/1.19.md),
  [1.20](guides/api/1.20.md).

Each adapter behaviour's module doc contains a callback reference
and a complete example:

- `Espex.SerialProxy`
- `Espex.ZWaveProxy`
- `Espex.InfraredProxy`
- `Espex.BluetoothScanner`
- `Espex.BluetoothProxy`
- `Espex.EntityProvider`
- `Espex.Sendspin`
- `Espex.Wizard`
- `Espex.HomeAssistantStates`
- `Espex.OutgoingTargetStore`
- `Espex.Mdns`

## Features

- ESPHome Native API frame encoding/decoding — plaintext and
  `Noise_NNpsk0_25519_ChaChaPoly_SHA256` encrypted transports; advertises
  API 1.20 (device capabilities RPC, proxy request acknowledgements,
  serial proxy ownership, port mode and identity, IR/RF transmit
  completion; see the API version guides)
- Runtime Noise PSK provisioning and rotation — Home Assistant can
  bootstrap a keyless node's key over plaintext (opt-in) or rotate it
  over the encrypted channel, with host-app persistence via
  `Espex.PskStore`
- TCP server with one process per client connection
- Sub-device support — advertise multiple logical devices under one node
- Built-in message handling for the Serial Proxy, Z-Wave Proxy, Infrared
  Proxy, and Bluetooth Proxy feature sets — the BLE side covers passive
  raw-advertisement scanning, active connections with cross-connection
  ownership locking, GATT read / write / notify, pairing, and
  `connections_free` reporting
- Server-side state push via `Espex.push_state/2` so adapters and
  `EntityProvider` implementations can update live values
- Runtime reconfiguration — `Espex.update_device_config/2` swaps the
  advertised identity, `Espex.update_adapters/2` swaps adapter modules,
  and `Espex.disconnect_clients/1` asks Home Assistant to reconnect and
  re-read entities, no supervisor restart
- Connected-client introspection — `Espex.connected_clients/1` enumerates
  live native-API connections (peer, client_info, API version, encrypted?,
  timestamps), with an `Espex.ConnectionListener` callback for change
  notifications
- Sendspin (`Espex.Sendspin`) — report a host's Sendspin client in the
  device capabilities and hand Home Assistant its pairing token over
  the encrypted channel
- Device wizard (`Espex.Wizard`) — onboarding pages Home Assistant
  shows when the device is added, showing your entities and asking the
  user to pick Home Assistant entities, which espex hands to your
  adapter (OTP 28+); an input can be linked to the picked entity's state
- Home Assistant states (`Espex.HomeAssistantStates`) — subscribe to
  Home Assistant entities and attributes, from the adapter or at runtime
  with `Espex.subscribe_home_assistant_state/2`, and receive their states
- IR/RF transmits run off the connection, with ESPHome's rules for
  superseded and overdue frames
- Dial-back (`:outgoing_connection`) — when no client is connected, the
  node dials Home Assistant, for networks where Home Assistant cannot
  reach it; a learned target is kept with `Espex.OutgoingTargetStore`
- Opt-in mDNS advertising (`_esphomelib._tcp`) via `Espex.Mdns` — ships an
  `Espex.Mdns.MdnsLite` adapter over the
  [`mdns_lite`](https://hex.pm/packages/mdns_lite) library for the Nerves
  case, and a behaviour for custom backends
- Pluggable hardware via behaviours:
  - `Espex.SerialProxy`
  - `Espex.ZWaveProxy`
  - `Espex.InfraredProxy`
  - `Espex.BluetoothScanner` (passive raw advertisements)
  - `Espex.BluetoothProxy` (active connect/disconnect, GATT, pairing)
  - `Espex.EntityProvider`
  - `Espex.PskStore` (persist a runtime-provisioned Noise PSK)
  - `Espex.ConnectionListener` (observe the connected-client set)
  - `Espex.Sendspin` (Sendspin client id and pairing token)
  - `Espex.Wizard` (device wizard pages and inputs)
  - `Espex.HomeAssistantStates` (Home Assistant entity states)
  - `Espex.OutgoingTargetStore` (persist the dial-back target)

## Installation

Add to your `mix.exs`:

```elixir
def deps do
  [
    {:espex, "~> 0.14"}
  ]
end
```

## Usage

Plaintext (no encryption):

```elixir
Espex.start_link(
  device_config: [name: "my-device", friendly_name: "My Device"],
  serial_proxy: MyApp.MySerialAdapter,
  zwave_proxy: MyApp.MyZWaveAdapter,
  infrared_proxy: MyApp.MyInfraredAdapter,
  entity_provider: MyApp.MyEntities
)
```

Encrypted (Noise_NNpsk0) — set `:psk` to either a 32-byte raw binary or a
base64-encoded string matching the format used in ESPHome YAML:

```elixir
Espex.start_link(
  device_config: [
    name: "my-device",
    friendly_name: "My Device",
    psk: "foIclFXDcBlfzi9oQNegJz/uRG/sgdIc956pX+GrC+A="
  ],
  entity_provider: MyApp.MyEntities
)
```

When a PSK is configured, plaintext clients are rejected with the
standard "encryption required" signal so Home Assistant's ESPHome
integration prompts the user for the key. Any adapter key you omit
disables that feature.

### Runtime key provisioning and rotation

Home Assistant can also set the PSK at runtime via
`NoiseEncryptionSetKeyRequest`. Two flows are supported:

- **Bootstrap (plaintext).** Set `accepts_key_provisioning: true` on a
  keyless node. It then advertises encryption support — HA's trigger to
  offer provisioning — and accepts a key over the plaintext channel.
  The first key crosses the wire in plaintext by protocol design, so
  only enable this on a trusted LAN. The flag is opt-in and defaults to
  `false` (no behaviour change for existing users).
- **Rotation (encrypted).** A node that already has a PSK always accepts
  a new key over its authenticated, encrypted channel — no flag needed.

A provisioned key takes effect on the **next** connection (each
connection copies the PSK at accept time; HA reconnects automatically).
Pass a [`Espex.PskStore`](`Espex.PskStore`) module as `:psk_store` to
persist the key so it survives a restart — without one, espex applies
the key to the running server only and logs a warning:

```elixir
Espex.start_link(
  device_config: [name: "my-device", accepts_key_provisioning: true],
  psk_store: MyApp.FilePskStore
)
```

### Connected clients

Enumerate the live native-API connections at any time — handy for a
"connected clients" dashboard:

```elixir
Espex.connected_clients(MyApp.EspexServer)
#=> [%Espex.ClientInfo{
#=>    peer: "192.168.1.5:54312",
#=>    client_info: "Home Assistant 2026.1.0",
#=>    api_version: {1, 16},
#=>    encrypted?: true,
#=>    connected_at: 1_750_000_000,
#=>    last_activity_at: 1_750_000_042
#=>  }]
```

To be notified when the set changes (instead of polling), pass a
`connection_listener` module implementing `Espex.ConnectionListener`. Its
`connections_changed/0` fires once per connect and once per disconnect;
on receipt, re-read `connected_clients/1`. Start the listener before the
Espex child (`:rest_for_one`) and reconcile on boot — the callback is
best-effort, while `connected_clients/1` is always the source of truth:

```elixir
children = [
  {MyApp.ClientTracker, []},
  {Espex,
   server_name: MyApp.EspexServer,
   device_config: [name: "my-device"],
   connection_listener: MyApp.ClientTracker}
]

Supervisor.start_link(children, strategy: :rest_for_one)
```

### mDNS advertising

Advertise the server as a `_esphomelib._tcp` service so ESPHome clients
auto-discover it. Add `:mdns_lite` to your application's deps (it's not
a runtime dep of espex) and wire the shipped adapter:

```elixir
# in your mix.exs
{:mdns_lite, "~> 0.8"}

# at start
Espex.start_link(
  device_config: [name: "my-device", ...],
  mdns: Espex.Mdns.MdnsLite
)
```

For non-Nerves setups (e.g. a host running Avahi), implement your own
adapter against the `Espex.Mdns` behaviour — just `advertise(service)`
and `withdraw(service_id)`:

```elixir
defmodule MyApp.AvahiAdapter do
  @behaviour Espex.Mdns

  @impl true
  def advertise(service), do: MyApp.Avahi.publish(service)

  @impl true
  def withdraw(id), do: MyApp.Avahi.unpublish(id)
end

Espex.start_link(mdns: MyApp.AvahiAdapter, ...)
```

## Development

```sh
mix deps.get
mix compile
mix test
mix credo --strict
mix dialyzer
```

An interactive demo that starts a server advertising a switch, button
and sensor and walks you through an HA connection:

```sh
mix run test/manual/live_demo.exs              # plaintext
ESPEX_ENCRYPT=1 mix run test/manual/live_demo.exs  # Noise-encrypted
```

## Roadmap

- [ ] Client-side library (connect to ESPHome devices instead of being one)

## License

MIT — see [LICENSE](LICENSE).
