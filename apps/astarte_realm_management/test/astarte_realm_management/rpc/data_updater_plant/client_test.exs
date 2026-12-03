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

defmodule Astarte.RealmManagement.RPC.DataUpdaterPlant.ClientTest do
  use ExUnit.Case

  alias Astarte.RealmManagement.RPC.DataUpdaterPlant.Client

  test "interface_installed_rpc/3 sends an RPC call with realm, name, and major" do
    await_unregistered()
    test_pid = self()

    server_pid =
      spawn_link(fn ->
        {:ok, _} = Horde.Registry.register(Registry.DataUpdaterRPC, :server, nil)

        receive do
          {:"$gen_call", from, msg} ->
            send(test_pid, {:rpc_call, msg})
            GenServer.reply(from, :ok)
        end
      end)

    await_registered(server_pid)

    assert :ok = Client.interface_installed_rpc("test_realm", "org.test.Interface", 1)
    assert_receive {:rpc_call, {:interface_installed, {"test_realm", "org.test.Interface", 1}}}
  end

  test "interface_installed_rpc/3 catches :exit and returns {:error, :rpc_failed}" do
    await_unregistered()

    assert {:error, :rpc_failed} =
             Client.interface_installed_rpc("test_realm", "org.test.Interface", 1)
  end

  defp await_registered(pid, attempts \\ 20)

  defp await_registered(_pid, 0),
    do: flunk("Test RPC receiver did not register in Horde.Registry")

  defp await_registered(pid, attempts) do
    case Horde.Registry.lookup(Registry.DataUpdaterRPC, :server) do
      [{^pid, _}] ->
        :ok

      _ ->
        Process.sleep(10)
        await_registered(pid, attempts - 1)
    end
  end

  defp await_unregistered(attempts \\ 20)

  defp await_unregistered(0),
    do: flunk("Test RPC receiver did not unregister from Horde.Registry")

  defp await_unregistered(attempts) do
    case Horde.Registry.lookup(Registry.DataUpdaterRPC, :server) do
      [] ->
        :ok

      _ ->
        Process.sleep(10)
        await_unregistered(attempts - 1)
    end
  end
end
