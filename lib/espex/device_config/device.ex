defmodule Espex.DeviceConfig.Device do
  @moduledoc """
  Description of an ESPHome sub-device.

  An ESPHome node can expose multiple logical devices. Each entity
  advertises which sub-device it belongs to via its `device_id` field.
  A top-level entity (attached to the node itself, not a sub-device)
  uses `device_id: 0` — which is the default for protobuf uint32 and
  therefore also the default when the field is omitted.

  Populate `Espex.DeviceConfig`'s `:devices` field with a list of
  these structs to declare the sub-devices exposed by your server.

  ## Relation

  `:relation` (new in 0.14.0) says how the sub-device relates to the node:

    * `:via` (the default) — a separate physical device reached through
      the node, such as a sensor behind a radio bridge
    * `:child` — a logical part of the node itself, such as one zone of a
      multi-zone controller

  Home Assistant versions that do not know the field treat every
  sub-device as `:via`.
  """

  alias Espex.Proto

  @typedoc "How a sub-device relates to the node that exposes it."
  @typedoc since: "0.14.0"
  @type relation :: :via | :child

  @type t :: %__MODULE__{
          id: pos_integer(),
          name: String.t(),
          area_id: non_neg_integer(),
          relation: relation()
        }

  @enforce_keys [:id, :name]
  defstruct [:id, :name, area_id: 0, relation: :via]

  @relations %{via: :DEVICE_RELATION_VIA, child: :DEVICE_RELATION_CHILD}

  @doc """
  Build a `%Device{}` from keyword options.

  Raises `ArgumentError` when `:relation` is neither `:via` nor `:child`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    device = struct!(__MODULE__, opts)

    if not is_map_key(@relations, device.relation) do
      raise ArgumentError, "sub-device relation must be :via or :child, got: #{inspect(device.relation)}"
    end

    device
  end

  @doc """
  Convert to the protobuf `DeviceInfo` message used inside
  `DeviceInfoResponse.devices`.
  """
  @spec to_proto(t()) :: Proto.DeviceInfo.t()
  def to_proto(%__MODULE__{} = device) do
    %Proto.DeviceInfo{
      device_id: device.id,
      name: device.name,
      area_id: device.area_id,
      relation: Map.fetch!(@relations, device.relation)
    }
  end
end
