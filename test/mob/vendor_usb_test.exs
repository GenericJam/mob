defmodule Mob.VendorUsbTest do
  use ExUnit.Case, async: true

  alias Mob.VendorUsb

  defmodule UsbScreen do
    use Mob.Screen

    def mount(%{test: test}, _session, socket),
      do: {:ok, Mob.Socket.assign(socket, :test, test)}

    def render(_assigns), do: %{type: :column, props: %{}, children: []}

    def handle_info(message, socket) do
      send(socket.assigns.test, {:screen_got, message})
      {:noreply, socket}
    end
  end

  describe "a screen" do
    test "gets each USB event once, decoded, and keeps running" do
      {:ok, router} = Mob.Screen.start_link(UsbScreen, %{test: self()})
      device = IO.iodata_to_binary(:json.encode(%{"vendor_id" => 0x04A9, "ref" => "usb/1"}))

      for {tag, session, payload} <- [
            {:devices_json, nil, "[#{device}]"},
            {:permission_granted_json, nil, device},
            {:permission_denied_json, nil, device},
            {:opened_json, 7, device},
            {:data, 7, <<1, 2, 3>>},
            {:write_complete, 7, %{bytes: 3}},
            {:control_complete, 7, <<0x01, 0x20>>},
            {:error, 7, :control_failed},
            {:error, nil, :unsupported},
            {:closed, 7, :normal},
            {:disconnected, 7, :detached}
          ] do
        send(router, {:peripheral, :vendor_usb, tag, session, payload})
      end

      # Takes the same way as the messages above, so the screen has had them all
      # once it answers. A screen stuck on one never does.
      Mob.Screen.get_socket(router)

      assert_received {:screen_got, {:peripheral, :vendor_usb, :devices, nil, [%{ref: "usb/1"}]}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :permission_granted, nil, %{}}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :permission_denied, nil, %{}}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :opened, 7, %{vendor_id: 0x04A9}}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :data, 7, <<1, 2, 3>>}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :write_complete, 7, %{bytes: 3}}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :control_complete, 7, <<1, 0x20>>}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :error, 7, :control_failed}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :error, nil, :unsupported}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :closed, 7, :normal}}
      assert_received {:screen_got, {:peripheral, :vendor_usb, :disconnected, 7, :detached}}
      refute_received {:screen_got, _message}
    end
  end

  # The host has no NIF library, so :mob_nif doesn't load: a control transfer
  # that passes the checks raises UndefinedFunctionError calling it, one that
  # fails them answers instead.
  defp control(request_type, opts) do
    socket = Mob.Socket.new(UsbScreen)
    assert VendorUsb.control_transfer(socket, 7, request_type, 0x01, opts) == socket
    assert_received {:peripheral, :vendor_usb, :error, 7, reason}
    refute_received {:peripheral, :vendor_usb, _, _, _}
    reason
  end

  defp reaches_device?(request_type, opts) do
    VendorUsb.control_transfer(Mob.Socket.new(UsbScreen), 7, request_type, 0x01, opts)
    refute_received {:peripheral, :vendor_usb, _, _, _}
    false
  rescue
    e in UndefinedFunctionError ->
      {e.module, e.function, e.arity} == {:mob_nif, :vendor_usb_control_transfer, 8}
  end

  describe "control_transfer/5 — checks before the device sees anything" do
    test "valid transfers in either direction reach the device" do
      assert reaches_device?(0x21, [])
      assert reaches_device?(0x21, value: 0xFFFF, index: 0xFFFF, data: List.duplicate(1, 4096))
      assert reaches_device?(0xA1, length: 1)
      assert reaches_device?(0xC0, length: 4096, timeout_ms: 60_000)
      assert reaches_device?(0x21, timeout_ms: 1)
    end

    test "value and index stay within 16 bits" do
      for {key, bad} <- [value: -1, value: 0x10000, index: -1, index: 0x10000, value: "1"] do
        assert control(0x21, [{key, bad}]) == :invalid_control_transfer
      end
    end

    test "the timeout is 1..60_000 ms; 0 would wait forever" do
      for bad <- [0, -1, 60_001, 1.5] do
        assert control(0x21, timeout_ms: bad) == :invalid_control_transfer
      end
    end

    test "a transfer from the device takes a length and no data" do
      assert control(0x80, []) == :invalid_control_transfer
      assert control(0x80, length: 0) == :invalid_control_transfer
      assert control(0x80, length: 4097) == :invalid_control_transfer
      assert control(0x80, length: 2, data: <<1>>) == :invalid_control_transfer
    end

    test "a transfer to the device takes data and no length" do
      assert control(0x00, length: 2) == :invalid_control_transfer
      assert control(0x00, length: 2, data: <<1, 2>>) == :invalid_control_transfer
    end

    test "data over 4 KiB is too large" do
      assert control(0x40, data: :binary.copy(<<0>>, 4097)) == :payload_too_large
    end

    test "request_type and request are bytes" do
      socket = Mob.Socket.new(UsbScreen)

      assert_raise FunctionClauseError, fn ->
        VendorUsb.control_transfer(socket, 7, 0x100, 0x01)
      end

      assert_raise FunctionClauseError, fn ->
        VendorUsb.control_transfer(socket, 7, 0x21, -1)
      end
    end
  end

  describe "bulk_write/4 — timeout" do
    test "0, which would wait forever, and anything out of 1..60_000 answer :invalid_timeout" do
      socket = Mob.Socket.new(UsbScreen)

      for bad <- [0, -1, 60_001, :infinity] do
        assert VendorUsb.bulk_write(socket, 7, <<1>>, timeout_ms: bad) == socket
        assert_received {:peripheral, :vendor_usb, :error, 7, :invalid_timeout}
      end
    end
  end

  describe "normalize_message/1 — devices_json" do
    test "decodes a list of device records" do
      json =
        IO.iodata_to_binary(
          :json.encode([
            %{
              "vendor_id" => 0x1234,
              "product_id" => 0x5678,
              "manufacturer" => "Acme Inc.",
              "product" => "Widget 9000",
              "serial" => "SN-000001",
              "ref" => "/dev/bus/usb/001/002"
            }
          ])
        )

      assert {:peripheral, :vendor_usb, :devices, nil, [device]} =
               VendorUsb.normalize_message({:peripheral, :vendor_usb, :devices_json, nil, json})

      assert device.vendor_id == 0x1234
      assert device.product_id == 0x5678
      assert device.manufacturer == "Acme Inc."
      assert device.product == "Widget 9000"
      assert device.serial == "SN-000001"
      assert device.ref == "/dev/bus/usb/001/002"
    end

    test "empty list passes through cleanly" do
      assert {:peripheral, :vendor_usb, :devices, nil, []} =
               VendorUsb.normalize_message(
                 {:peripheral, :vendor_usb, :devices_json, nil,
                  IO.iodata_to_binary(:json.encode([]))}
               )
    end

    test "tolerates missing optional string fields" do
      json =
        IO.iodata_to_binary(
          :json.encode([
            %{
              "vendor_id" => 0x1234,
              "product_id" => 0x5678,
              "ref" => "/dev/bus/usb/001/002"
            }
          ])
        )

      assert {:peripheral, :vendor_usb, :devices, nil, [device]} =
               VendorUsb.normalize_message({:peripheral, :vendor_usb, :devices_json, nil, json})

      assert device.manufacturer == nil
      assert device.product == nil
      assert device.serial == nil
    end
  end

  describe "normalize_message/1 — permission events" do
    test "permission_granted_json becomes :permission_granted with a device map" do
      json =
        IO.iodata_to_binary(
          :json.encode(%{
            "vendor_id" => 0x1234,
            "product_id" => 0x5678,
            "ref" => "/dev/bus/usb/001/002"
          })
        )

      assert {:peripheral, :vendor_usb, :permission_granted, nil, device} =
               VendorUsb.normalize_message(
                 {:peripheral, :vendor_usb, :permission_granted_json, nil, json}
               )

      assert device.ref == "/dev/bus/usb/001/002"
    end

    test "permission_denied_json becomes :permission_denied" do
      json = IO.iodata_to_binary(:json.encode(%{"ref" => "/dev/bus/usb/001/002"}))

      assert {:peripheral, :vendor_usb, :permission_denied, nil, device} =
               VendorUsb.normalize_message(
                 {:peripheral, :vendor_usb, :permission_denied_json, nil, json}
               )

      assert device.ref == "/dev/bus/usb/001/002"
    end
  end

  describe "normalize_message/1 — opened_json" do
    test "decodes opened with session id and device payload" do
      json =
        IO.iodata_to_binary(
          :json.encode(%{
            "vendor_id" => 0x1234,
            "product_id" => 0x5678,
            "ref" => "/dev/bus/usb/001/002"
          })
        )

      assert {:peripheral, :vendor_usb, :opened, 7, device} =
               VendorUsb.normalize_message({:peripheral, :vendor_usb, :opened_json, 7, json})

      assert device.vendor_id == 0x1234
    end
  end

  describe "normalize_message/1 — passthrough" do
    test "non-JSON peripheral events pass through unchanged" do
      msg = {:peripheral, :vendor_usb, :data, 7, <<1, 2, 3>>}
      assert VendorUsb.normalize_message(msg) == msg
    end

    test "write_complete passes through unchanged" do
      msg = {:peripheral, :vendor_usb, :write_complete, 7, %{bytes: 4}}
      assert VendorUsb.normalize_message(msg) == msg
    end

    test "error event passes through unchanged" do
      msg = {:peripheral, :vendor_usb, :error, 7, :write_timeout}
      assert VendorUsb.normalize_message(msg) == msg
    end

    test "unrelated messages pass through unchanged" do
      msg = {:something, :else}
      assert VendorUsb.normalize_message(msg) == msg
    end
  end
end
