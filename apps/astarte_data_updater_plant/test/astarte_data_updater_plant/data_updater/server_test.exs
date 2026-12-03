#
# This file is part of Astarte.
#
# Copyright 2025 - 2026 SECO Mind Srl
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#    http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# SPDX-License-Identifier: Apache-2.0
#

defmodule Astarte.DataUpdaterPlant.DataUpdater.ServerTest do
  use ExUnit.Case

  import Mox

  alias Astarte.Core.Device
  alias Astarte.DataUpdaterPlant.DatabaseTestHelper
  alias Astarte.DataUpdaterPlant.DataUpdater
  alias Astarte.DataUpdaterPlant.RPC.Server.Core, as: RPCCore
  alias Astarte.DataUpdaterPlant.RPC.VMQPlugin.ClientMock

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    realm = "autotestrealm#{System.unique_integer([:positive])}"
    {:ok, _keyspace_name} = DatabaseTestHelper.create_test_keyspace(realm)

    on_exit(fn ->
      DatabaseTestHelper.destroy_local_test_keyspace(realm)
    end)

    {:ok, realm: realm}
  end

  describe "missing interface installation notification" do
    test "DataUpdater subscribes on /emptyCache and disconnects via VMQPlugin on interface_installed",
         %{realm: realm} do
      encoded_device_id = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
      {:ok, device_id} = Device.decode_device_id(encoded_device_id)
      missing_interface = "com.missing.Interface"
      major_version = 1

      DatabaseTestHelper.insert_device(realm, device_id,
        introspection: %{missing_interface => major_version},
        pending_empty_cache: true
      )

      ts = DateTime.utc_now() |> DateTime.to_unix(:microsecond) |> Kernel.*(10)

      DataUpdater.handle_connection(realm, encoded_device_id, "10.0.0.1", gen_tracking_id(), ts)

      expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      DataUpdater.handle_control(
        realm,
        encoded_device_id,
        "/emptyCache",
        "",
        gen_tracking_id(),
        ts
      )

      state_after_empty_cache = DataUpdater.dump_state(realm, encoded_device_id)
      expected_topic = "interface_installed:#{realm}:#{missing_interface}:#{major_version}"
      assert state_after_empty_cache.connected == true
      assert MapSet.member?(state_after_empty_cache.subscribed_topics, expected_topic)

      test_pid = self()
      expected_client_id = "#{realm}/#{encoded_device_id}"

      expect(ClientMock, :disconnect, fn %{client_id: ^expected_client_id, discard_state: true} ->
        send(test_pid, :disconnect_called)
        :ok
      end)

      assert :ok = RPCCore.interface_installed(realm, missing_interface, major_version)
      assert_receive :disconnect_called

      state_after_install = DataUpdater.dump_state(realm, encoded_device_id)
      assert state_after_install.connected == false
      assert state_after_install.subscribed_topics == MapSet.new()
    end

    test "DataUpdater unsubscribes without disconnecting when interface was removed from introspection",
         %{realm: realm} do
      encoded_device_id = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
      {:ok, device_id} = Device.decode_device_id(encoded_device_id)
      missing_interface = "com.missing.RemovedInterface"
      major_version = 1

      DatabaseTestHelper.insert_device(realm, device_id,
        introspection: %{missing_interface => major_version},
        pending_empty_cache: true
      )

      ts = DateTime.utc_now() |> DateTime.to_unix(:microsecond) |> Kernel.*(10)

      DataUpdater.handle_connection(realm, encoded_device_id, "10.0.0.1", gen_tracking_id(), ts)

      expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      DataUpdater.handle_control(
        realm,
        encoded_device_id,
        "/emptyCache",
        "",
        gen_tracking_id(),
        ts
      )

      expected_topic = "interface_installed:#{realm}:#{missing_interface}:#{major_version}"

      assert MapSet.member?(
               DataUpdater.dump_state(realm, encoded_device_id).subscribed_topics,
               expected_topic
             )

      # Device removes the missing interface from its introspection
      DataUpdater.handle_introspection(
        realm,
        encoded_device_id,
        "",
        gen_tracking_id(),
        ts + 10_000
      )

      Phoenix.PubSub.subscribe(Astarte.DataUpdaterPlant.PubSub, expected_topic)
      assert :ok = RPCCore.interface_installed(realm, missing_interface, major_version)
      assert_receive {:interface_installed, ^expected_topic, ^missing_interface, ^major_version}

      state_after_install = await_topic_unsubscribed(realm, encoded_device_id, expected_topic)
      assert state_after_install.connected == true
      assert state_after_install.subscribed_topics == MapSet.new()
    end

    test "DataUpdater handles VMQPlugin disconnect failure gracefully without crashing",
         %{realm: realm} do
      encoded_device_id = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
      {:ok, device_id} = Device.decode_device_id(encoded_device_id)
      missing_interface = "com.missing.FailingDisconnect"
      major_version = 1

      DatabaseTestHelper.insert_device(realm, device_id,
        introspection: %{missing_interface => major_version},
        pending_empty_cache: true
      )

      ts = DateTime.utc_now() |> DateTime.to_unix(:microsecond) |> Kernel.*(10)

      DataUpdater.handle_connection(realm, encoded_device_id, "10.0.0.1", gen_tracking_id(), ts)

      expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      DataUpdater.handle_control(
        realm,
        encoded_device_id,
        "/emptyCache",
        "",
        gen_tracking_id(),
        ts
      )

      expected_topic = "interface_installed:#{realm}:#{missing_interface}:#{major_version}"

      assert MapSet.member?(
               DataUpdater.dump_state(realm, encoded_device_id).subscribed_topics,
               expected_topic
             )

      test_pid = self()
      expected_client_id = "#{realm}/#{encoded_device_id}"

      expect(ClientMock, :disconnect, fn %{client_id: ^expected_client_id, discard_state: true} ->
        send(test_pid, :disconnect_attempted)
        {:error, :vmq_error}
      end)

      assert :ok = RPCCore.interface_installed(realm, missing_interface, major_version)
      assert_receive :disconnect_attempted

      state_after_install = DataUpdater.dump_state(realm, encoded_device_id)
      assert state_after_install.connected == true
      assert state_after_install.subscribed_topics == MapSet.new()
    end
  end

  defp await_topic_unsubscribed(realm, encoded_device_id, topic, attempts \\ 20)

  defp await_topic_unsubscribed(realm, encoded_device_id, _topic, 0) do
    DataUpdater.dump_state(realm, encoded_device_id)
  end

  defp await_topic_unsubscribed(realm, encoded_device_id, topic, attempts) do
    state = DataUpdater.dump_state(realm, encoded_device_id)

    if MapSet.member?(state.subscribed_topics, topic) do
      Process.sleep(10)
      await_topic_unsubscribed(realm, encoded_device_id, topic, attempts - 1)
    else
      state
    end
  end

  defp gen_tracking_id do
    message_id = :erlang.unique_integer([:monotonic]) |> Integer.to_string()
    delivery_tag = {:injected_msg, make_ref()}
    {message_id, delivery_tag}
  end
end
