defmodule Espex.Wizard.Entity do
  @moduledoc since: "0.12.0"
  @moduledoc """
  An entity of this device that a wizard page shows the user, for
  example a switch to turn on.

    * `key` — the key the entity has in its `ListEntities*Response`
    * `device_id` — the `device_id` of that response; `0` (the default)
      for the main device
    * `description` — optional text shown with it, up to 255 bytes
    * `platform` (new in 0.14.0) — the kind of entity, such as `:switch`
      (see `t:platform/0`). Keys are only unique within a platform and
      device to a client, so set it: without it, a client cannot tell a
      sensor and a switch with the same key apart.
    * `role` (new in 0.14.0) — optional stable name a client can recognise
      the entity by, such as `"sendspin.enabled"`. Always
      `<component>.<name>` in `a-z`, `0-9` and `_`, up to 63 bytes, and
      unique within the wizard.
  """

  @typedoc """
  The platforms a wizard page can show, as ESPHome names them. `:date`,
  `:time` and `:datetime` are the three datetime entities. ESPHome does
  not allow cameras or media players on a wizard page.
  """
  @typedoc since: "0.14.0"
  @type platform ::
          :alarm_control_panel
          | :binary_sensor
          | :button
          | :climate
          | :cover
          | :date
          | :datetime
          | :event
          | :fan
          | :infrared
          | :light
          | :lock
          | :number
          | :radio_frequency
          | :select
          | :sensor
          | :switch
          | :text
          | :text_sensor
          | :time
          | :update
          | :valve
          | :water_heater

  @type t :: %__MODULE__{
          key: non_neg_integer(),
          device_id: non_neg_integer(),
          description: String.t() | nil,
          platform: platform() | nil,
          role: String.t() | nil
        }

  @enforce_keys [:key]
  defstruct [:key, device_id: 0, description: nil, platform: nil, role: nil]
end
