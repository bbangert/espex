defmodule Espex.Api120Test do
  # API 1.20, and the fields ESPHome added alongside it: the keepalive
  # interval, sub-device relations and the cover commands. Over real TCP.
  use ExUnit.Case, async: true

  import Espex.Test.TcpClient
  import ExUnit.CaptureLog

  alias Espex.DeviceConfig.Device
  alias Espex.Proto

  defmodule CoverProvider do
    @behaviour Espex.EntityProvider

    @impl true
    def list_entities do
      [%Proto.ListEntitiesCoverResponse{key: 1, name: "Blinds", supports_toggle: true, supports_stop_tilt: true}]
    end

    @impl true
    def initial_states, do: []

    @impl true
    def handle_command(command) do
      send(:espex_api_120_covers, {:command, command})
      :ok
    end
  end

  defp start(context, opts) do
    defaults = [
      name: :"espex_sup_#{context.test}",
      server_name: :"espex_server_#{context.test}",
      port: 0,
      device_config: [name: "api120"]
    ]

    pid = start_supervised!({Espex, Keyword.merge(defaults, opts)})
    {:ok, port} = Espex.Supervisor.bound_port(pid)
    %{pid: pid, port: port}
  end

  defp hello(port) do
    socket = connect(port)
    send_struct(socket, %Proto.HelloRequest{client_info: "api120-test", api_version_major: 1, api_version_minor: 20})
    {:ok, %Proto.HelloResponse{} = hello, rest} = recv_struct(socket)
    {socket, hello, rest}
  end

  defp read_timeout(pid) do
    {:ok, {_flags, children}} = Espex.Supervisor.init(pid)

    Enum.find_value(children, fn
      %{id: {ThousandIsland, _}, start: {_, _, [opts]}} -> opts[:read_timeout]
      %{start: {ThousandIsland, _, [opts]}} -> opts[:read_timeout]
      _ -> nil
    end)
  end

  test "hello advertises API 1.20", context do
    {_socket, hello, _rest} = hello(start(context, []).port)
    assert {hello.api_version_major, hello.api_version_minor} == {1, 20}
  end

  describe "keepalive interval" do
    test "is not sent for the default", context do
      {_socket, hello, _rest} = hello(start(context, []).port)
      assert hello.keepalive_interval == 0
    end

    test "is not sent when shorter than the default", context do
      {_socket, hello, _rest} = hello(start(context, keepalive_idle_ms: 30_000).port)
      assert hello.keepalive_interval == 0
    end

    test "is sent in seconds when longer", context do
      {_socket, hello, _rest} = hello(start(context, keepalive_idle_ms: 300_000).port)
      assert hello.keepalive_interval == 300
    end

    test "the default read timeout outlasts the keepalive window" do
      assert read_timeout(device_config: [name: "x"]) == 180_000
      assert read_timeout(device_config: [name: "x"], keepalive_idle_ms: 300_000) == 420_000
    end

    test "a read timeout inside the keepalive window is kept, with a warning" do
      opts = [device_config: [name: "x"], keepalive_idle_ms: 300_000, read_timeout: 180_000]

      assert capture_log(fn -> assert read_timeout(opts) == 180_000 end) =~
               "read_timeout (180000 ms) is not above keepalive_idle_ms + keepalive_grace_ms (360000 ms)"
    end
  end

  describe "sub-device relation" do
    test "reaches the client, and defaults to via", context do
      devices = [Device.new(id: 1, name: "Sensor"), Device.new(id: 2, name: "Zone", relation: :child)]
      {socket, _hello, rest} = hello(start(context, device_config: [name: "api120", devices: devices]).port)
      send_struct(socket, %Proto.DeviceInfoRequest{})

      assert {:ok, %Proto.DeviceInfoResponse{devices: [sensor, zone]}, _rest} = recv_struct(socket, rest)
      assert sensor.relation == :DEVICE_RELATION_VIA
      assert zone.relation == :DEVICE_RELATION_CHILD
    end

    test "any other relation is refused" do
      assert_raise ArgumentError, ~r/must be :via or :child, got: :parent/, fn ->
        Device.new(id: 1, name: "Sensor", relation: :parent)
      end
    end
  end

  test "cover toggle and stop tilt are advertised and reach the provider", context do
    Process.register(self(), :espex_api_120_covers)
    {socket, _hello, rest} = hello(start(context, entity_provider: CoverProvider).port)
    send_struct(socket, %Proto.ListEntitiesRequest{})

    assert {:ok, %Proto.ListEntitiesCoverResponse{supports_toggle: true, supports_stop_tilt: true}, _rest} =
             recv_struct(socket, rest)

    send_struct(socket, %Proto.CoverCommandRequest{key: 1, toggle: true})
    assert_receive {:command, %Proto.CoverCommandRequest{key: 1, toggle: true, stop_tilt: false}}, 1_000

    send_struct(socket, %Proto.CoverCommandRequest{key: 1, stop_tilt: true})
    assert_receive {:command, %Proto.CoverCommandRequest{key: 1, toggle: false, stop_tilt: true}}, 1_000
  end

  test "crash report and stored YAML are not advertised, and asking for them is harmless", context do
    {socket, _hello, rest} = hello(start(context, []).port)
    send_struct(socket, %Proto.DeviceCapabilitiesRequest{})

    assert {:ok, %Proto.DeviceCapabilitiesResponse{crash_report: nil, store_yaml: nil}, rest} =
             recv_struct(socket, rest)

    send_struct(socket, %Proto.CrashReportRequest{})
    send_struct(socket, %Proto.GetYamlRequest{})
    send_struct(socket, %Proto.PingRequest{})
    assert {:ok, %Proto.PingResponse{}, _rest} = recv_struct(socket, rest)
  end
end
