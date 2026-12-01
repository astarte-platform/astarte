#
# This file is part of Astarte.
#
# Copyright 2026 Clea Srl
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

defmodule Astarte.TestSuite.Binding do
  @moduledoc """
  Bindings required to use isolated configuration in test processes.

  Configure the provider once for the test run with
  `config :astarte_test_suite, :binding_provider, ProviderModule`.
  """

  @doc """
  Binds the instance identifier in the calling process.

  The suite calls this function before preparing the database in `setup_all`
  and again in the `setup` of each test.
  """
  @callback bind_instance(String.t()) :: :ok

  @doc false
  @spec provider!() :: module()
  def provider!, do: Application.fetch_env!(:astarte_test_suite, :binding_provider)
end
