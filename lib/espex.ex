defmodule Espex do
  @moduledoc """
  ESPHome Native API server library.

  Espex implements the [ESPHome Native API](https://esphome.io/components/api.html)
  protocol over TCP, letting an Elixir application expose itself as an
  ESPHome device to clients such as Home Assistant. The wire protocol,
  connection lifecycle, and optional Noise-encrypted transport all live
  here; hardware is plugged in through behaviours.

  ## Documentation map

    * [Architecture](architecture.html) — supervision tree, the
      connection/dispatch split, wire protocol, encryption, and the
      `push_state/2` broadcast path
    * [Entity types](entity_types.html) — per-type cookbook for the
      common ESPHome entities (Switch, BinarySensor, Sensor, Button,
      Light, Cover, Climate) with proto structs and example snippets
    * API version guides — what each ESPHome API version added and how
      espex implements it: [1.15](1.15.html), [1.16](1.16.html),
      [1.17](1.17.html), [1.18](1.18.html), [1.19](1.19.html),
      [1.20](1.20.html)
    * `Espex.SerialProxy`, `Espex.ZWaveProxy`, `Espex.InfraredProxy`,
      `Espex.BluetoothScanner`, `Espex.BluetoothProxy`,
      `Espex.EntityProvider`, `Espex.Sendspin`, `Espex.Wizard`,
      `Espex.HomeAssistantStates`, `Espex.Mdns` — the hardware and
      feature behaviours, each with callback reference and a complete
      example adapter

  ## Quick start

  Start under your own supervision tree:

      children = [
        {Espex,
         device_config: [name: "my-device", friendly_name: "My Device"],
         serial_proxy: MyApp.MySerialAdapter,
         zwave_proxy: MyApp.MyZWaveAdapter,
         infrared_proxy: MyApp.MyInfraredAdapter,
         entity_provider: MyApp.MyEntities}
      ]

      Supervisor.start_link(children, strategy: :one_for_one)

  Any adapter key you omit disables that feature. For encrypted
  transport, set `:psk` on `:device_config`:

      device_config: [
        name: "my-device",
        psk: "foIclFXDcBlfzi9oQNegJz/uRG/sgdIc956pX+GrC+A="
      ]

  For the full start option list see `Espex.Supervisor`.

  ## Pushing state

  Call `push_state/2` from anywhere in your application to broadcast
  an entity state update to every currently-connected client:

      Espex.push_state(%Espex.Proto.SensorStateResponse{
        key: 1003,
        state: 21.3,
        missing_state: false
      })

  ## Connected clients

  Enumerate the live native-API connections with `connected_clients/1`,
  and subscribe to changes by configuring an `Espex.ConnectionListener`:

      Espex.connected_clients(MyApp.EspexServer)
      #=> [%Espex.ClientInfo{peer: "192.168.1.5:54312", encrypted?: true, ...}]

  ## Runtime reconfiguration

  Change the advertised device identity, or the entity set your
  `Espex.EntityProvider` returns, without restarting the server:

      :ok = Espex.update_device_config(MyApp.EspexServer, friendly_name: "Garage Bridge")
      :ok = Espex.disconnect_clients(MyApp.EspexServer)

  `update_device_config/2` and `update_adapters/2` apply to the next
  accepted connection; `disconnect_clients/1` asks the current clients
  to leave, and Home Assistant reconnects a few seconds later and
  re-reads everything.
  """

  alias Espex.{ClientInfo, DeviceConfig, HomeAssistantStates, Server}
  alias Espex.Supervisor, as: EspexSupervisor

  @typedoc "Why the server is asking a client to disconnect; see `disconnect_clients/2`."
  @type disconnect_reason :: :unspecified | :provisioning_closed

  @doc """
  `child_spec/1` — makes `{Espex, opts}` usable as a child spec.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: opts[:name] || __MODULE__,
      start: {Espex.Supervisor, :start_link, [opts]},
      type: :supervisor,
      restart: :permanent
    }
  end

  @doc """
  Start the full Espex supervision tree with the given options.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  defdelegate start_link(opts), to: Espex.Supervisor

  @doc """
  Return the running server's `%DeviceConfig{}`. Accepts an optional
  server name for non-default supervisor setups.
  """
  @spec device_config(GenServer.server()) :: DeviceConfig.t()
  def device_config(server \\ Server), do: Server.device_config(server)

  @doc since: "0.10.0"
  @doc """
  Replace or merge the running server's `%DeviceConfig{}`.

  Pass a keyword list to **merge** onto the current config — every key
  omitted keeps its value, so a Noise PSK that Home Assistant provisioned
  at runtime is never clobbered by a rename — or a full `%DeviceConfig{}`
  to **replace** it wholesale. Both forms validate the PSK
  (`{:error, :invalid_psk_length}`); the keyword form also refuses an
  unknown key (`{:error, {:unknown_key, key}}`) and `:port`
  (`{:error, {:immutable_key, :port}}`). Any error leaves the config
  untouched.

  The change takes effect on the **next** accepted connection. Each
  connection snapshots the config at accept time, so clients already
  connected keep the identity they saw at connect; call
  `disconnect_clients/1` afterwards — in that order — to have Home
  Assistant reconnect and re-read `DeviceInfo`.

  Two things do not follow the config at runtime: the TCP listener keeps
  the `:port` it was bound with, and an mDNS advertiser started with
  `:mdns` keeps advertising the `name` / `mac_address` it was given at
  start. Restart the supervisor to change either. Prefer changing
  `:friendly_name` over `:name`: Home Assistant identifies an ESPHome
  device by `name` and may refuse a reconnect whose name differs from the
  one it paired with.

  `server` defaults to `Espex.Server` — pass your custom name if you
  started the supervisor with `:server_name`.
  """
  @spec update_device_config(GenServer.server(), DeviceConfig.t() | keyword()) :: :ok | {:error, term()}
  def update_device_config(server \\ Server, config_or_opts) do
    Server.update_device_config(server, config_or_opts)
  end

  @doc since: "0.10.0"
  @doc """
  Replace some or all of the running server's adapter modules.

  `changes` is a keyword list or map from feature to module, with `nil`
  disabling that feature; any feature omitted keeps its current adapter.
  The keys are the adapter options `Espex.Supervisor` accepts:
  `:serial_proxy`, `:zwave_proxy`, `:infrared_proxy`,
  `:bluetooth_scanner`, `:bluetooth_proxy`, `:entity_provider`,
  `:psk_store`, `:connection_listener`, `:sendspin`, `:wizard`,
  `:home_assistant_states`, `:outgoing_target_store`. An unknown key is
  `{:error, {:unknown_adapter, key}}` and a value that is neither `nil`
  nor a loadable module is `{:error, {:invalid_adapter, key, value}}`,
  as is a `:wizard` adapter on OTP older than 28; either leaves the
  adapters untouched.

      :ok = Espex.update_adapters(MyApp.EspexServer, bluetooth_scanner: nil, bluetooth_proxy: nil)
      :ok = Espex.disconnect_clients(MyApp.EspexServer)

  The change takes effect on the **next** accepted connection. A
  connection captures the adapter map at accept time, along with
  everything derived from it: the entity and serial-instance lists, and
  the Bluetooth / Z-Wave feature flags in `DeviceInfo`. Clients already
  connected keep using the adapters they started with, so call
  `disconnect_clients/1` afterwards to have Home Assistant reconnect and
  pick up the new feature set.

  `server` defaults to `Espex.Server`.
  """
  @spec update_adapters(GenServer.server(), keyword() | map()) :: :ok | {:error, term()}
  def update_adapters(server \\ Server, changes) when is_list(changes) or is_non_struct_map(changes) do
    Server.update_adapters(server, changes)
  end

  @doc since: "0.10.0"
  @doc """
  Ask every currently-connected client to disconnect.

  Each connection sends a `DisconnectRequest` — the same message ESPHome
  firmware sends before it reboots — and closes its socket once the
  client answers with `DisconnectResponse`, or after `disconnect_grace_ms`
  (see `Espex.Supervisor`) if it never does. A connection that has not
  finished its hello or Noise handshake is closed outright.

  Home Assistant treats this as an *expected* disconnect: it reconnects
  about five seconds later without backoff, sends a fresh `DeviceInfoRequest`
  and `ListEntitiesRequest`, and reconciles its entity registry against
  the answer — entities added *and* removed since the last connection
  show up. Call it after `update_device_config/2` or `update_adapters/2`,
  after the list your `Espex.EntityProvider.list_entities/0` returns has
  changed, or after your serial-proxy instances changed.

  Fire-and-forget: this returns `:ok` as soon as the request has been
  handed to each connection process, and nothing is sent to a client
  that is already being disconnected. Use an `Espex.ConnectionListener`
  or `connected_clients/1` to observe the drop and the return.

  `reason` is carried in `DisconnectRequest.reason` (ESPHome 2026.7+;
  the argument is new in 0.10.0):

    * `:unspecified` (default) — an ordinary reconnect request; Home
      Assistant comes back after its cooldown.
    * `:provisioning_closed` — the device's provisioning window has
      expired and it must be reset before it accepts another
      connection. Home Assistant surfaces this as a distinct config-flow
      error instead of retrying.

  `server_name` defaults to `Espex.Server`; pass it explicitly when you
  also pass a reason.
  """
  @spec disconnect_clients(atom(), disconnect_reason()) :: :ok
  def disconnect_clients(server_name \\ Server, reason \\ :unspecified)
      when reason in [:unspecified, :provisioning_closed] do
    registry = EspexSupervisor.registry_name(server_name)

    Registry.dispatch(registry, :subscribers, fn entries ->
      Enum.each(entries, fn {pid, _} -> send(pid, {:espex_disconnect, reason}) end)
    end)
  end

  @doc """
  Broadcast an entity-state struct to every currently-connected client.

  Pass any `%Espex.Proto.*StateResponse{}` (e.g.
  `%Espex.Proto.SensorStateResponse{key: k, state: 21.3}`). Clients that
  subscribed via `SubscribeStatesRequest` will receive the frame over
  their socket.

  `server_name` defaults to `Espex.Server` — pass your custom name if
  you started the supervisor with `:server_name`.
  """
  @spec push_state(atom(), struct()) :: :ok
  def push_state(server_name \\ Server, %_{} = struct) do
    registry = EspexSupervisor.registry_name(server_name)

    Registry.dispatch(registry, :subscribers, fn entries ->
      Enum.each(entries, fn {pid, _} -> send(pid, {:espex_state_update, struct}) end)
    end)
  end

  @doc since: "0.7.0"
  @doc """
  Broadcast a Z-Wave home-ID change to **every** connected client.

  Mirrors ESPHome's `APIServer::on_zwave_proxy_request`, which sends
  `HOME_ID_CHANGE` to all active clients rather than only the subscribed
  one. Home Assistant learns the network identity from this message: the
  `zwave_js` integration starts (or updates) its config-flow the moment
  it arrives, even on a connection that never issued
  `ZWAVE_PROXY_REQUEST_TYPE_SUBSCRIBE`. Broadcasting to all is what lets
  a controller hot-plugged *after* a client connected be discovered
  without a reconnect.

  A Z-Wave adapter should call this from its home-ID change path (see
  `Espex.ZWaveProxy`) instead of messaging the single subscriber. Pass
  the 4-byte big-endian home ID; a zeroed value is a valid "network
  gone" signal and is delivered as-is.

  `server_name` defaults to `Espex.Server`.
  """
  @spec push_zwave_home_id(atom(), <<_::32>>) :: :ok
  def push_zwave_home_id(server_name \\ Server, <<_::binary-size(4)>> = home_id_bytes) do
    registry = EspexSupervisor.registry_name(server_name)

    Registry.dispatch(registry, :subscribers, fn entries ->
      Enum.each(entries, fn {pid, _} ->
        send(pid, {:espex_zwave_home_id_changed, home_id_bytes})
      end)
    end)
  end

  @doc since: "0.12.0"
  @doc """
  Broadcast a serial proxy port's new identity (API 1.18).

  Call this from an `Espex.SerialProxy` adapter when the device behind a
  port changes, for example when a USB device is attached or removed.
  Each connection forwards it as a `SerialProxyIdentity` only if its
  client sent `SubscribeSerialProxyIdentityRequest` and the connection
  advertises `identity.instance`; others drop it. See "Identity" in
  `Espex.SerialProxy`.

  `server_name` defaults to `Espex.Server`.
  """
  @spec push_serial_proxy_identity(atom(), Espex.SerialProxy.Identity.t()) :: :ok
  def push_serial_proxy_identity(server_name \\ Server, %Espex.SerialProxy.Identity{} = identity) do
    registry = EspexSupervisor.registry_name(server_name)

    Registry.dispatch(registry, :subscribers, fn entries ->
      Enum.each(entries, fn {pid, _} -> send(pid, {:espex_serial_proxy_identity, identity}) end)
    end)
  end

  @doc since: "0.12.0"
  @doc """
  Subscribe to a Home Assistant entity's state at runtime.

  `subscription` is an `Espex.HomeAssistantStates.Subscription`, an
  entity id string, or a keyword list of its fields:

      :ok = Espex.subscribe_home_assistant_state("sun.sun")
      :ok = Espex.subscribe_home_assistant_state(MyApp.EspexServer, entity_id: "sun.sun", attribute: "elevation")

  Clients that already subscribed to Home Assistant states are sent the
  new entry at once; others get it when they subscribe. States arrive at
  the `:home_assistant_states` adapter's
  `c:Espex.HomeAssistantStates.handle_state/3`.

  The entry lives in memory and is lost if the espex server restarts.
  Return entries that must last from
  `c:Espex.HomeAssistantStates.subscriptions/0` instead. An entry that
  is already in the table from elsewhere is not sent again.

  Returns `{:error, :invalid_subscription}` for a bad entity id,
  attribute or key. `server` defaults to `Espex.Server`.
  """
  @spec subscribe_home_assistant_state(
          GenServer.server(),
          HomeAssistantStates.Subscription.t() | String.t() | keyword()
        ) ::
          :ok | {:error, :invalid_subscription}
  def subscribe_home_assistant_state(server \\ Server, subscription) do
    with {:ok, entry} <- to_subscription(subscription) do
      Server.put_ha_subscription(server, :runtime, entry)
    end
  end

  @doc since: "0.12.0"
  @doc """
  Remove an entry added with `subscribe_home_assistant_state/2`.

  Takes the same forms. Entries from
  `c:Espex.HomeAssistantStates.subscriptions/0` or wizard links stay.
  Clients are sent nothing, as the protocol has no unsubscribe: Home
  Assistant keeps sending the entity's state until it reconnects, and
  espex drops it. Returns `:ok` for an entry that is not subscribed.
  """
  @spec unsubscribe_home_assistant_state(
          GenServer.server(),
          HomeAssistantStates.Subscription.t() | String.t() | keyword()
        ) :: :ok | {:error, :invalid_subscription}
  def unsubscribe_home_assistant_state(server \\ Server, subscription) do
    with {:ok, entry} <- to_subscription(subscription) do
      Server.delete_ha_subscription(server, :runtime, entry)
    end
  end

  defp to_subscription(entity_id) when is_binary(entity_id),
    do: HomeAssistantStates.Subscription.new(entity_id: entity_id)

  defp to_subscription(subscription), do: HomeAssistantStates.Subscription.new(subscription)

  @doc since: "0.5.0"
  @doc """
  List the currently-connected native-API clients as
  `Espex.ClientInfo` structs.

  This is a non-blocking read of the connection Registry — the source of
  truth for the live set. Pass a custom `:server_name` if you started the
  supervisor with one; it defaults to `Espex.Server`.

  Entries appear from TCP accept (so a client that hasn't finished its
  `HelloRequest` yet shows `client_info: nil` / `api_version: nil`) and
  vanish when the connection closes. To be told *when* the set changes
  without polling, configure an `Espex.ConnectionListener`.

      Espex.connected_clients(MyApp.EspexServer)
      #=> [%Espex.ClientInfo{client_info: "Home Assistant 2026.1.0", ...}]
  """
  @spec connected_clients(atom()) :: [ClientInfo.t()]
  def connected_clients(server_name \\ Server) do
    registry = EspexSupervisor.client_registry_name(server_name)
    # Unique-registry entries are {key, pid, value}; key/pid are ignored
    # ($_ / :_) and the ClientInfo value ($1) is returned for every entry.
    Registry.select(registry, [{{:_, :_, :"$1"}, [], [:"$1"]}])
  end
end
