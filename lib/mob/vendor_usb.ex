defmodule Mob.VendorUsb do
  @moduledoc """
  Raw USB host access via vendor bulk endpoints. **Android only.**

  No permission required at the OS-permission level, but Android prompts the
  user to grant per-device access via the system dialog when you call
  `request_permission/2`. The grant is per app + device + session; granting
  "always" only sticks if the user ticks the checkbox.

  iOS calls return the socket unchanged and emit
  `{:peripheral, :vendor_usb, :error, nil, :unsupported}`. See
  `Mob.Ble` for iOS-friendly equivalent transports.
  the (forthcoming) `Mob.Midi` or `Mob.Ble`.

  ## Lifecycle

  ```
  list_devices/1          → {:peripheral, :vendor_usb, :devices, _, [device, …]}
  request_permission/2    → {:peripheral, :vendor_usb, :permission_granted, _, device}
                            {:peripheral, :vendor_usb, :permission_denied, _, device}
  open/2                  → {:peripheral, :vendor_usb, :opened, session, device}
                            {:peripheral, :vendor_usb, :error, nil, reason}
  bulk_write/4            → {:peripheral, :vendor_usb, :write_complete, session, %{bytes: n}}
                            (or :error for failures)
  control_transfer/5      → {:peripheral, :vendor_usb, :control_complete, session, binary}
                            (or :error for failures)
  start_reading/3         → {:peripheral, :vendor_usb, :data, session, binary}
                            (delivered repeatedly; use stop_reading/2 to halt)
  stop_reading/2
  close/2                 → {:peripheral, :vendor_usb, :closed, session, reason}
  ```

  Any unsolicited `{:peripheral, :vendor_usb, :disconnected, session, reason}`
  may arrive at any time (cable unplug, device removed). After
  `:disconnected`, the session handle is dead — drop your reference and call
  `list_devices/1` again to reacquire.

  ## Example: a USB echo demo

  This shape works for any USB device that exposes bulk IN/OUT
  endpoints. Substitute the VID/PID and frame format for your device.

      defmodule MyApp.UsbScreen do
        use Mob.Screen
        alias Mob.VendorUsb

        @my_vid 0x1234
        @my_pid 0x5678

        def mount(_p, _s, socket) do
          {:ok,
           socket
           |> Mob.Socket.assign(:devices, [])
           |> Mob.Socket.assign(:session, nil)
           |> VendorUsb.list_devices(vendor_id: @my_vid)}
        end

        def handle_info({:peripheral, :vendor_usb, :devices, _, devices}, socket) do
          {:noreply, Mob.Socket.assign(socket, :devices, devices)}
        end

        def handle_info({:peripheral, :vendor_usb, :permission_granted, _, dev}, socket) do
          {:noreply, VendorUsb.open(socket, dev, interface: 0)}
        end

        def handle_info({:peripheral, :vendor_usb, :opened, session, _dev}, socket) do
          socket =
            socket
            |> Mob.Socket.assign(:session, session)
            |> VendorUsb.start_reading(session)
            |> VendorUsb.bulk_write(session, "hello")

          {:noreply, socket}
        end

        def handle_info({:peripheral, :vendor_usb, :data, _session, binary}, socket) do
          IO.inspect(binary, label: "from device")
          {:noreply, socket}
        end

        def handle_info({:peripheral, :vendor_usb, :disconnected, _, _}, socket) do
          {:noreply, Mob.Socket.assign(socket, :session, nil)}
        end
      end

  ## From a process that isn't a screen

  Events go to the process that made the call. A `Mob.Screen` gets them as
  documented here. Any other process, say a `GenServer` that owns the session,
  gets the device records still encoded and passes each event through
  `normalize_message/1` first:

      def handle_info({:peripheral, :vendor_usb, _, _, _} = event, state) do
        event |> Mob.VendorUsb.normalize_message() |> handle_usb(state)
      end

  The calls only pass the socket through, so such a process gives them `nil`.

  ## Order

  Writes and control transfers of a session run one after another, in the order
  they were called. `close/2` waits for the ones before it.

  ## Framing is your problem

  This module is byte-level. USB bulk endpoints do *not* preserve message
  boundaries — the bytes you wrote in one `bulk_write/4` call may arrive
  on the other end split across multiple chunks, or coalesced with later
  writes. Likewise, `:data` events deliver whatever the OS happens to
  hand back from a read; do not assume one event corresponds to one
  logical message.

  If your device uses a framed protocol (length-prefix, COBS, SLIP,
  delimiters, fixed-size records), implement the framer in a layer
  above this one. A reasonable pattern is a `GenServer` that owns the
  session, accumulates incoming chunks into a buffer, and drains
  complete frames out for higher-level consumers.

  ## Device shape

  Devices arrive as maps:

      %{
        vendor_id:    0x1234,
        product_id:   0x5678,
        manufacturer: "Acme Inc.",
        product:      "Widget 9000",
        serial:       "SN-000001",
        # opaque handle the OS uses to refer to this device. Treat as a
        # binary; do not parse. Pass back to `request_permission/2` etc.
        ref:          "/dev/bus/usb/001/002"
      }

  ## Session handles

  `open/2` delivers an integer session handle. Session handles are valid
  until `:disconnected` or `close/2`. They are *not* persistent across app
  restarts — re-enumerate after launch.

  ## Buffer ownership

  Binaries you pass to `bulk_write/4` are copied into a native-side buffer
  before the NIF returns. Binaries delivered via `:data` are owned by the
  BEAM — they will outlive the underlying USB read buffer.

  ## Limits

  Maximum write size per call: 16 KiB. Larger writes are rejected with
  `{:error, :payload_too_large}`. Read chunks are bounded by the USB max
  packet size for the endpoint (typically 64 B Full Speed, 512 B High
  Speed); the native read loop coalesces packets into BEAM-side binaries
  bounded by `:read_chunk_bytes` (16 KiB at most).

  When the device goes away, `{:peripheral, :vendor_usb, :disconnected,
  session, reason}` is the session's last event, with reason `:detached`, or
  `:io_error` when the read loop notices first. Writes and control transfers
  still waiting are dropped, without results of their own.
  """

  @type device :: %{
          vendor_id: non_neg_integer(),
          product_id: non_neg_integer(),
          manufacturer: String.t() | nil,
          product: String.t() | nil,
          serial: String.t() | nil,
          ref: String.t()
        }

  @type event :: {:peripheral, :vendor_usb, atom(), session() | nil, term()}

  @type session :: integer()

  @max_write_bytes 16 * 1024

  # Linux's usbfs, which Android's controlTransfer goes through, refuses a
  # control transfer whose data stage is longer than a memory page, 4 KiB or
  # more. The protocol's own limit (wLength) is 65535.
  @max_control_bytes 4096
  # Android takes 0 as "wait forever".
  @max_timeout_ms 60_000

  @doc """
  Enumerate connected USB devices.

  Result: `{:peripheral, :vendor_usb, :devices, nil, [device, …]}`

  Options:
    * `:vendor_id` — filter to a single VID
    * `:product_id` — filter to a single PID (only meaningful with VID)

  Filtering happens native-side; an empty result is a real "no matching
  device", not a permission/availability issue.
  """
  @spec list_devices(Mob.Socket.t(), keyword()) :: Mob.Socket.t()
  def list_devices(socket, opts \\ []) do
    filter =
      %{}
      |> maybe_put_filter("vendor_id", Keyword.get(opts, :vendor_id))
      |> maybe_put_filter("product_id", Keyword.get(opts, :product_id))

    json = :json.encode(filter)
    :mob_nif.vendor_usb_list_devices(json)
    socket
  end

  defp maybe_put_filter(map, _key, nil), do: map
  defp maybe_put_filter(map, key, val), do: Map.put(map, key, val)

  @doc """
  Ask the OS to prompt the user to grant access to a specific device.

  `device` is the map returned by `list_devices/1`. Only the `:ref` field
  is consulted, but it is convenient to pass the whole map.

  Result:
    * `{:peripheral, :vendor_usb, :permission_granted, nil, device}`
    * `{:peripheral, :vendor_usb, :permission_denied,  nil, device}`

  Idempotent. If the user has already granted access, the granted message
  fires immediately without showing a dialog.
  """
  @spec request_permission(Mob.Socket.t(), device()) :: Mob.Socket.t()
  def request_permission(socket, %{ref: ref} = _device) when is_binary(ref) do
    :mob_nif.vendor_usb_request_permission(ref)
    socket
  end

  @doc """
  Open a permitted device and claim an interface.

  Options:
    * `:interface` — interface number (default `0`)
    * `:endpoint_in` — bulk IN endpoint address (e.g. `0x81`); if omitted,
      the first bulk IN endpoint on the interface is auto-selected
    * `:endpoint_out` — bulk OUT endpoint address (e.g. `0x01`); if
      omitted, the first bulk OUT endpoint on the interface is
      auto-selected

  Result:
    * `{:peripheral, :vendor_usb, :opened, session, device}`
    * `{:peripheral, :vendor_usb, :error, nil, reason}` — common reasons:
      `:no_permission`, `:device_gone`, `:interface_busy`,
      `:no_bulk_endpoints`
  """
  @spec open(Mob.Socket.t(), device(), keyword()) :: Mob.Socket.t()
  def open(socket, %{ref: ref}, opts \\ []) when is_binary(ref) do
    fields =
      %{"ref" => ref, "interface" => Keyword.get(opts, :interface, 0)}
      |> maybe_put_filter("endpoint_in", Keyword.get(opts, :endpoint_in))
      |> maybe_put_filter("endpoint_out", Keyword.get(opts, :endpoint_out))

    json = :json.encode(fields)
    :mob_nif.vendor_usb_open(json)
    socket
  end

  @doc """
  Send bytes to the device's bulk OUT endpoint.

  `data` may be a binary or iolist; it is flattened and copied native-side
  before the NIF returns. Maximum size: #{@max_write_bytes} bytes.

  Options:
    * `:timeout_ms` — write timeout, `1..#{@max_timeout_ms}` (default `1000`).
      `0`, which Android takes as "wait forever", is refused: writes and
      control transfers of a session run one at a time, so it would hold up
      every later one, and `close/2`.

  Result:
    * `{:peripheral, :vendor_usb, :write_complete, session, %{bytes: n}}`
    * `{:peripheral, :vendor_usb, :error, session, reason}` — among them
      `:payload_too_large` and `:invalid_timeout`, sent before anything
      reaches the device
  """
  @spec bulk_write(Mob.Socket.t(), session(), iodata(), keyword()) :: Mob.Socket.t()
  def bulk_write(socket, session, data, opts \\ []) when is_integer(session) do
    bin = IO.iodata_to_binary(data)
    timeout = Keyword.get(opts, :timeout_ms, 1000)

    cond do
      byte_size(bin) == 0 ->
        socket

      byte_size(bin) > @max_write_bytes ->
        send(self(), {:peripheral, :vendor_usb, :error, session, :payload_too_large})
        socket

      timeout not in 1..@max_timeout_ms ->
        send(self(), {:peripheral, :vendor_usb, :error, session, :invalid_timeout})
        socket

      true ->
        :mob_nif.vendor_usb_bulk_write(session, bin, timeout)
        socket
    end
  end

  @doc """
  Make a control transfer on endpoint 0, for example to reset the device's
  protocol state or to read its status.

  `request_type` and `request` are the first two bytes of the USB setup packet,
  each `0..255`. Bit 7 of `request_type` gives the direction: set, the device
  sends up to `:length` bytes; clear, it receives `:data`.

  Options:
    * `:value`, `:index` — the setup packet's other fields, `0..65535`
      (default `0`)
    * `:data` — bytes to send, at most #{@max_control_bytes} (default none).
      Only for transfers to the device.
    * `:length` — most bytes to receive, `1..#{@max_control_bytes}`. Required
      for transfers from the device, which send no `:data`; must stay `0`
      (the default) for transfers to it.
    * `:timeout_ms` — `1..#{@max_timeout_ms}` (default `1000`), as for
      `bulk_write/4`.

  #{@max_control_bytes} bytes is a cap that holds on every phone: the kernel
  refuses a longer data stage than a memory page, and pages are 4 KiB or
  larger.

  Results go to the calling process, like those of `bulk_write/4`:
    * `{:peripheral, :vendor_usb, :control_complete, session, binary}` with the
      bytes received, `""` when sending
    * `{:peripheral, :vendor_usb, :error, session, :control_failed}` — the
      device refused the request or didn't answer in time
    * `{:peripheral, :vendor_usb, :error, session, :payload_too_large}` —
      `:data` over #{@max_control_bytes} bytes; nothing is sent
    * `{:peripheral, :vendor_usb, :error, session, :invalid_control_transfer}` —
      any other option out of range, or `:data`/`:length` that don't match the
      direction; nothing is sent

  Raises `FunctionClauseError` when `request_type` or `request` is outside
  `0..255`, and `ArgumentError` when `:data` isn't iodata.

  Resetting a still image (PTP) device that stopped answering:

      VendorUsb.control_transfer(socket, session, 0x21, 0x66)
  """
  @spec control_transfer(Mob.Socket.t(), session(), 0..255, 0..255, keyword()) :: Mob.Socket.t()
  def control_transfer(socket, session, request_type, request, opts \\ [])
      when is_integer(session) and request_type in 0..255 and request in 0..255 do
    value = Keyword.get(opts, :value, 0)
    index = Keyword.get(opts, :index, 0)
    data = opts |> Keyword.get(:data, "") |> IO.iodata_to_binary()
    length = Keyword.get(opts, :length, 0)
    timeout = Keyword.get(opts, :timeout_ms, 1000)

    case control_problem(request_type, value, index, data, length, timeout) do
      nil ->
        :mob_nif.vendor_usb_control_transfer(
          session,
          request_type,
          request,
          value,
          index,
          data,
          length,
          timeout
        )

      reason ->
        send(self(), {:peripheral, :vendor_usb, :error, session, reason})
    end

    socket
  end

  # The same checks, in the same order, as MobUsbSession.controlProblem in the
  # generated app's Kotlin.
  defp control_problem(request_type, value, index, data, length, timeout) do
    receives? = Bitwise.band(request_type, 0x80) != 0

    cond do
      value not in 0..0xFFFF or index not in 0..0xFFFF ->
        :invalid_control_transfer

      timeout not in 1..@max_timeout_ms ->
        :invalid_control_transfer

      receives? and (data != "" or length not in 1..@max_control_bytes) ->
        :invalid_control_transfer

      not receives? and length != 0 ->
        :invalid_control_transfer

      byte_size(data) > @max_control_bytes ->
        :payload_too_large

      true ->
        nil
    end
  end

  @doc """
  Start a continuous read loop on the bulk IN endpoint.

  After this call, every chunk read native-side is delivered as
  `{:peripheral, :vendor_usb, :data, session, binary}` to the calling
  process. Stop with `stop_reading/2`.

  Several reads are always waiting for the device, so it never has to wait for
  the app, and a pause in the middle of a transfer loses nothing. Empty reads
  (zero-length packets, or a stalled endpoint failing each read) don't stop
  the loop; a long run of them slows it to about 100 reads a second.

  Options:
    * `:read_chunk_bytes` — most bytes per message, up to `16384` (the
      default), rounded up to whole packets. A message is shorter when the
      device ends a transfer.

  Idempotent: while one read loop runs, calling again does nothing.
  """
  @spec start_reading(Mob.Socket.t(), session(), keyword()) :: Mob.Socket.t()
  def start_reading(socket, session, opts \\ []) when is_integer(session) do
    chunk = Keyword.get(opts, :read_chunk_bytes, 16 * 1024)
    :mob_nif.vendor_usb_start_reading(session, chunk)
    socket
  end

  @doc """
  Stop the read loop started by `start_reading/3`.

  Returns once the reads still with the kernel are handed back. Any data they
  hold arrives before it returns, so no `:data` follows it. Runs on a dirty
  scheduler, as it can wait about a tenth of a second.
  """
  @spec stop_reading(Mob.Socket.t(), session()) :: Mob.Socket.t()
  def stop_reading(socket, session) when is_integer(session) do
    :mob_nif.vendor_usb_stop_reading(session)
    socket
  end

  @doc """
  Close a device session, releasing the interface and freeing the file
  descriptor. Idempotent.

  Writes and control transfers called before it run first, in order, then the
  read loop stops. Emits `{:peripheral, :vendor_usb, :closed, session, :ok}`
  after their results, as the session's last event. Calls made after it
  answer `{:peripheral, :vendor_usb, :error, session, :no_session}`.
  """
  @spec close(Mob.Socket.t(), session()) :: Mob.Socket.t()
  def close(socket, session) when is_integer(session) do
    :mob_nif.vendor_usb_close(session)
    socket
  end

  # ── Event normalization ────────────────────────────────────────────────
  #
  # The Android NIF delivers a few high-cardinality events with their
  # payloads as JSON binaries (`:devices_json`, `:permission_granted_json`,
  # `:permission_denied_json`, `:opened_json`) to keep the C/JNI side
  # simple. `Mob.Screen` calls `normalize_message/1` once before the
  # screen's `handle_info/2` runs, so user code only sees the public event
  # shape documented at the top of this module.

  @doc """
  Decodes an event into the shape documented in this module.

  For processes other than screens; a `Mob.Screen` does this itself. Returns
  events that need no decoding, and any other term, unchanged.
  """
  @spec normalize_message(event() | term()) :: event() | term()
  def normalize_message({:peripheral, :vendor_usb, :devices_json, _, json})
      when is_binary(json) do
    devices = json |> :json.decode() |> Enum.map(&device_from_map/1)
    {:peripheral, :vendor_usb, :devices, nil, devices}
  end

  def normalize_message({:peripheral, :vendor_usb, :permission_granted_json, _, json}) do
    {:peripheral, :vendor_usb, :permission_granted, nil, device_from_map(:json.decode(json))}
  end

  def normalize_message({:peripheral, :vendor_usb, :permission_denied_json, _, json}) do
    {:peripheral, :vendor_usb, :permission_denied, nil, device_from_map(:json.decode(json))}
  end

  def normalize_message({:peripheral, :vendor_usb, :opened_json, session, json}) do
    {:peripheral, :vendor_usb, :opened, session, device_from_map(:json.decode(json))}
  end

  def normalize_message(other), do: other

  defp device_from_map(map) when is_map(map) do
    %{
      vendor_id: Map.get(map, "vendor_id"),
      product_id: Map.get(map, "product_id"),
      manufacturer: Map.get(map, "manufacturer"),
      product: Map.get(map, "product"),
      serial: Map.get(map, "serial"),
      ref: Map.get(map, "ref")
    }
  end
end
