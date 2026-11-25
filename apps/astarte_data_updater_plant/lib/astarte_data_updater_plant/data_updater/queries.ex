#
# This file is part of Astarte.
#
# Copyright 2018 - 2025 SECO Mind Srl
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

defmodule Astarte.DataUpdaterPlant.DataUpdater.Queries do
  @moduledoc """
  This module provides functions for querying the database related to device properties and interfaces.
  """
  alias Astarte.Core.CQLUtils
  alias Astarte.Core.Device, as: CoreDevice
  alias Astarte.Core.Device.Capabilities
  alias Astarte.Core.InterfaceDescriptor
  alias Astarte.Core.Mapping
  alias Astarte.DataAccess.Consistency
  alias Astarte.DataAccess.Device
  alias Astarte.DataAccess.Device.DeletionInProgress
  alias Astarte.DataAccess.KvStore
  alias Astarte.DataAccess.Realms.IndividualProperty
  alias Astarte.DataAccess.Realms.Realm
  alias Astarte.DataAccess.Repo
  alias Astarte.DataUpdaterPlant.Config
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.KeyAgreement.HandshakeState
  alias Astarte.Secrets
  alias COSE.Keys.Symmetric

  import Ecto.Query
  require Logger

  def all_device_owned_property_endpoint_paths!(
        realm,
        device_id,
        interface_descriptor,
        endpoint_id
      ) do
    %InterfaceDescriptor{interface_id: interface_id, storage: storage} = interface_descriptor

    keyspace_name = Realm.keyspace_name(realm)

    q =
      from(storage)
      |> select([s], s.path)
      |> where(device_id: ^device_id, interface_id: ^interface_id, endpoint_id: ^endpoint_id)
      |> put_query_prefix(keyspace_name)

    Repo.all(q, consistency: Consistency.device_info(:read))
  end

  def set_pending_empty_cache(realm, device_id, pending_empty_cache) do
    keyspace_name = Realm.keyspace_name(realm)

    device =
      from d in Device,
        prefix: ^keyspace_name,
        where: [device_id: ^device_id],
        update: [set: [pending_empty_cache: ^pending_empty_cache]]

    case Repo.safe_update_all(device, [], consistency: Consistency.device_info(:write)) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        _ =
          Logger.warning(
            "Cannot set pending empty cache for device #{CoreDevice.encode_device_id(device_id)}: #{inspect(reason)}",
            realm: realm,
            tag: "set_pending_empty_cache_fail"
          )

        {:error, reason}
    end
  end

  defp remove_property_row(
         keyspace,
         table,
         device_id,
         interface_id,
         endpoint_id,
         path,
         opts \\ []
       ) do
    query =
      from table,
        prefix: ^keyspace,
        where: [
          device_id: ^device_id,
          interface_id: ^interface_id,
          endpoint_id: ^endpoint_id,
          path: ^path
        ]

    opts = Keyword.merge(opts, consistency: Consistency.device_info(:write))

    _ = Repo.delete_all(query, opts)
  end

  def insert_path_into_db(
        realm,
        device_id,
        %InterfaceDescriptor{storage_type: :multi_interface_individual_datastream_dbtable} =
          interface_descriptor,
        mapping,
        path,
        value_timestamp,
        reception_timestamp,
        opts
      ) do
    # FIXME: this inserts a row in `individual_properties` even if the interface is datastream
    insert_path(
      realm,
      device_id,
      interface_descriptor,
      mapping,
      path,
      value_timestamp,
      reception_timestamp,
      opts
    )
  end

  def insert_path_into_db(
        realm,
        device_id,
        %InterfaceDescriptor{storage_type: :one_object_datastream_dbtable} = interface_descriptor,
        mapping,
        path,
        value_timestamp,
        reception_timestamp,
        opts
      ) do
    # FIXME: this inserts a row in `individual_properties` even if the interface is datastream
    insert_path(
      realm,
      device_id,
      interface_descriptor,
      mapping,
      path,
      value_timestamp,
      reception_timestamp,
      opts
    )
  end

  defp insert_path(
         realm,
         device_id,
         interface_descriptor,
         mapping,
         path,
         value_timestamp,
         reception_timestamp,
         opts
       ) do
    %InterfaceDescriptor{interface_id: interface_id} = interface_descriptor
    %Mapping{endpoint_id: endpoint_id} = mapping
    keyspace_name = Realm.keyspace_name(realm)
    timestamp = div(reception_timestamp, 10_000) |> DateTime.from_unix!(:microsecond)
    reception_timestamp_submillis = rem(reception_timestamp, 10_000)

    # TODO: :reception_timestamp_submillis is just a place holder right now
    entry = %{
      device_id: device_id,
      interface_id: interface_id,
      endpoint_id: endpoint_id,
      path: path,
      reception_timestamp: timestamp,
      reception_timestamp_submillis: reception_timestamp_submillis,
      datetime_value: DateTime.from_unix!(value_timestamp, :microsecond)
    }

    opts =
      [
        prefix: keyspace_name,
        consistency: Consistency.device_info(:write)
      ]
      |> Keyword.merge(opts)

    # TODO: do not hardcode IndividualProperty here
    case Repo.safe_insert_all(IndividualProperty, [entry], opts) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Error while upserting path: #{path} (reason: #{inspect(reason)}).")
        {:error, :database_error}
    end
  end

  def delete_property_from_db(realm, device_id, interface_descriptor, endpoint_id, path) do
    %InterfaceDescriptor{storage: storage, interface_id: interface_id} = interface_descriptor
    keyspace_name = Realm.keyspace_name(realm)

    _ = remove_property_row(keyspace_name, storage, device_id, interface_id, endpoint_id, path)
    :ok
  end

  def get_device_status(realm, device_id) do
    keyspace_name = Realm.keyspace_name(realm)

    stats =
      Device
      |> where(device_id: ^device_id)
      |> select([
        :capabilities,
        :total_received_msgs,
        :total_received_bytes,
        :introspection,
        :exchanged_bytes_by_interface,
        :exchanged_msgs_by_interface,
        :shared_secret
      ])
      |> put_query_prefix(keyspace_name)
      |> Repo.one(consistency: Consistency.device_info(:read))

    # When adding a new capability, it appears as `nil` when read from the db
    # we normalize it to make sure we get back a capabilities struct with the default values
    # for unset capabilities
    capabilities = normalize_capabilities(stats.capabilities)

    {:ok, shared_secret} = maybe_decrypt_shared_secret(realm, stats.shared_secret)

    # register the shared key status in DUP state, assuming that if the key is found in db
    # it has been established correctly
    encrypted_endpoints_key_status =
      case shared_secret do
        %Symmetric{k: key} -> HandshakeState.restore(key)
        _ -> :uninitialized
      end

    %{
      capabilities: capabilities,
      introspection: stats.introspection,
      total_received_msgs: stats.total_received_msgs,
      total_received_bytes: stats.total_received_bytes,
      initial_interface_exchanged_bytes: stats.exchanged_bytes_by_interface,
      initial_interface_exchanged_msgs: stats.exchanged_msgs_by_interface,
      shared_secret: shared_secret,
      encrypted_endpoints_key: encrypted_endpoints_key_status
    }
  end

  def set_device_connected!(realm, device_id, timestamp, ip_address) do
    set_connection_info!(realm, device_id, timestamp, ip_address)

    ttl = heartbeat_interval_seconds() * 8
    refresh_device_connected!(realm, device_id, ttl)
  end

  def maybe_refresh_device_connected!(realm, device_id) do
    with {:ok, remaining_ttl} <- get_connected_remaining_ttl(realm, device_id) do
      if remaining_ttl < heartbeat_interval_seconds() * 2 do
        Logger.debug("Refreshing connected status", tag: "refresh_device_connected")
        write_ttl = heartbeat_interval_seconds() * 8
        refresh_device_connected!(realm, device_id, write_ttl)
      else
        :ok
      end
    end
  end

  defp heartbeat_interval_seconds do
    Config.device_heartbeat_interval_ms!() |> div(1000)
  end

  defp set_connection_info!(realm, device_id, timestamp, ip_address) do
    keyspace_name = Realm.keyspace_name(realm)
    timestamp = Ecto.Type.cast!(:utc_datetime_usec, timestamp)

    %Device{device_id: device_id}
    |> Ecto.Changeset.change(
      last_connection: timestamp,
      last_seen_ip: ip_address
    )
    |> Repo.update!(prefix: keyspace_name, consistency: Consistency.device_info(:write))
  end

  defp refresh_device_connected!(realm, device_id, ttl) do
    keyspace_name = Realm.keyspace_name(realm)

    changeset =
      %Device{device_id: device_id}
      |> Ecto.Changeset.change(connected: true)

    opts = [prefix: keyspace_name, ttl: ttl, consistency: Consistency.device_info(:write)]

    # We use `insert` here because Exandra does not support ttl on updates.
    # However, this is an upsert in Scylla.
    Repo.insert!(changeset, opts)
  end

  defp get_connected_remaining_ttl(realm, device_id) do
    keyspace_name = Realm.keyspace_name(realm)

    query =
      Device
      |> where(device_id: ^device_id)
      |> select([device], fragment("TTL(?)", device.connected))
      |> put_query_prefix(keyspace_name)

    case Repo.safe_fetch_one(query, consistency: Consistency.device_info(:read)) do
      {:ok, n} ->
        {:ok, n}

      {:error, :not_found} ->
        {:error, :device_not_found}

      {:error, reason} ->
        _ =
          Logger.warning(
            "Could not get remaining connection ttl for #{CoreDevice.encode_device_id(device_id)}",
            realm: "realm",
            tag: "get_connected_remaining_ttl_fail"
          )

        {:error, reason}
    end
  end

  def set_device_disconnected!(
        realm,
        device_id,
        timestamp_ms,
        total_received_msgs,
        total_received_bytes,
        interface_exchanged_msgs,
        interface_exchanged_bytes,
        clean_session \\ false
      ) do
    keyspace_name = Realm.keyspace_name(realm)
    timestamp_ms = Ecto.Type.cast!(:utc_datetime_usec, timestamp_ms)

    changeset =
      %Device{device_id: device_id}
      |> Ecto.Changeset.change(
        connected: false,
        last_disconnection: timestamp_ms,
        total_received_msgs: total_received_msgs,
        total_received_bytes: total_received_bytes,
        exchanged_bytes_by_interface: interface_exchanged_bytes,
        exchanged_msgs_by_interface: interface_exchanged_msgs
      )
      |> maybe_reset_shared_secret(clean_session)

    opts = [
      prefix: keyspace_name,
      consistency: Consistency.device_info(:write),
      allow_insert: false,
      allow_stale: true
    ]

    Repo.update!(changeset, opts)

    :ok
  end

  def fetch_device_introspection_minors(realm, device_id) do
    keyspace_name = Realm.keyspace_name(realm)

    query =
      Device
      |> select([d], d.introspection_minor)
      |> where(device_id: ^device_id)
      |> put_query_prefix(keyspace_name)

    consistency = Consistency.device_info(:read)

    Repo.safe_fetch_one(query, consistency: consistency)
  end

  def get_device_groups(realm, device_id) do
    keyspace_name = Realm.keyspace_name(realm)

    query =
      Device
      |> select([d], d.groups)
      |> where(device_id: ^device_id)
      |> put_query_prefix(keyspace_name)

    consistency = Consistency.device_info(:read)

    with {:ok, groups} <- Repo.safe_fetch_one(query, consistency: consistency) do
      {:ok, Map.keys(groups)}
    end
  end

  def update_device_introspection!(realm, device_id, introspection, introspection_minor) do
    keyspace_name = Realm.keyspace_name(realm)

    changeset =
      %Device{device_id: device_id}
      |> Ecto.Changeset.change(
        introspection: introspection,
        introspection_minor: introspection_minor
      )

    opts = [prefix: keyspace_name, consistency: Consistency.device_info(:write)]

    Repo.update!(changeset, opts)
  end

  def add_old_interfaces(realm, device_id, old_interfaces) do
    keyspace_name = Realm.keyspace_name(realm)

    device =
      from d in Device,
        prefix: ^keyspace_name,
        where: d.device_id == ^device_id,
        update: [set: [old_introspection: fragment(" old_introspection + ?", ^old_interfaces)]]

    case Repo.safe_update_all(device, [], consistency: Consistency.device_info(:write)) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        encoded_device_id = CoreDevice.encode_device_id(device_id)

        _ =
          Logger.warning(
            "Could not update old introspection on device #{encoded_device_id}, reason: #{inspect(reason)}",
            realm: realm,
            tag: "add_old_interfaces_fail"
          )

        {:error, reason}
    end
  end

  def remove_old_interfaces(realm, device_id, old_interfaces) do
    keyspace_name = Realm.keyspace_name(realm)

    old_interfaces = MapSet.new(old_interfaces)

    device =
      from d in Device,
        prefix: ^keyspace_name,
        where: d.device_id == ^device_id,
        update: [set: [old_introspection: fragment(" old_introspection - ?", ^old_interfaces)]]

    case Repo.safe_update_all(device, [], consistency: Consistency.device_info(:write)) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        encoded_device_id = CoreDevice.encode_device_id(device_id)

        _ =
          Logger.warning(
            "Could not update old introspection on device #{encoded_device_id}, reason: #{inspect(reason)}",
            realm: realm,
            tag: "remove_old_interfaces_fail"
          )

        {:error, reason}
    end
  end

  def register_device_with_interface(realm, device_id, interface_name, interface_major) do
    keyspace_name = Realm.keyspace_name(realm)
    encoded_device_id = CoreDevice.encode_device_id(device_id)

    devices_by_interface = %{
      group: "devices-by-interface-#{interface_name}-v#{interface_major}",
      key: encoded_device_id
    }

    devices_on_interface = %{
      group: "devices-with-data-on-interface-#{interface_name}-v#{interface_major}",
      key: encoded_device_id
    }

    opts = [prefix: keyspace_name, consistency: Consistency.device_info(:write)]

    with {:ok, _} <- Repo.safe_insert_all(KvStore, [devices_by_interface], opts),
         {:ok, _} <- Repo.safe_insert_all(KvStore, [devices_on_interface], opts) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "Database error: cannot register device-interface pair, reason: #{inspect(reason)}."
        )

        {:error, reason}
    end
  end

  def unregister_device_with_interface(realm, device_id, interface_name, interface_major) do
    keyspace_name = Realm.keyspace_name(realm)
    group = "devices-by-interface-#{interface_name}-v#{interface_major}"
    encoded_device_id = CoreDevice.encode_device_id(device_id)

    query =
      from(KvStore)
      |> where(group: ^group, key: ^encoded_device_id)
      |> put_query_prefix(keyspace_name)

    case Repo.safe_delete_all(query, consistency: Consistency.device_info(:write)) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Database error: cannot unregister device-interface pair: #{inspect(reason)}."
        )

        {:error, reason}
    end
  end

  def check_device_exists(realm, device_id) do
    keyspace_name = Realm.keyspace_name(realm)

    query =
      Device
      |> select([d], d.device_id)
      |> where(device_id: ^device_id)
      |> put_query_prefix(keyspace_name)

    case Repo.safe_fetch_one(query, consistency: Consistency.device_info(:read)) do
      {:ok, _} -> {:ok, true}
      {:error, :not_found} -> {:ok, false}
      {:error, reason} -> {:error, reason}
    end
  end

  def set_device_capabilities(realm_name, device_id, capabilities) do
    keyspace_name = Realm.keyspace_name(realm_name)

    device =
      %Device{device_id: device_id}
      |> Ecto.Changeset.change(%{capabilities: capabilities})

    opts = [prefix: keyspace_name, consistency: Consistency.device_info(:write)]

    with {:ok, _device} <- Repo.update(device, opts) do
      :ok
    end
  end

  def retrieve_property_values(realm, device_id, interface_descriptor, mapping) do
    %InterfaceDescriptor{
      storage_type: :multi_interface_individual_properties_dbtable,
      interface_id: interface_id,
      storage: storage
    } = interface_descriptor

    %Mapping{endpoint_id: endpoint_id, value_type: value_type} = mapping

    column_name = CQLUtils.type_to_db_column_name(value_type) |> String.to_existing_atom()
    keyspace_name = Realm.keyspace_name(realm)

    from(storage)
    |> select(^[:path, column_name])
    |> where(device_id: ^device_id, interface_id: ^interface_id, endpoint_id: ^endpoint_id)
    |> put_query_prefix(keyspace_name)
    |> Repo.all(consistency: Consistency.device_info(:read))
  end

  def get_datastream_maximum_storage_retention(realm) do
    keyspace_name = Realm.keyspace_name(realm)

    query =
      KvStore
      |> where(group: "realm_config", key: "datastream_maximum_storage_retention")
      |> select([v], fragment("blobAsInt(?)", v.value))
      |> put_query_prefix(keyspace_name)

    consistency = Consistency.domain_model(:read)

    case Repo.safe_fetch_one(query, consistency: consistency) do
      {:ok, n} -> {:ok, n}
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  def fetch_path_expiry(realm, device_id, interface_descriptor, %Mapping{} = mapping, path)
      when is_binary(device_id) and is_binary(path) do
    %InterfaceDescriptor{interface_id: interface_id} = interface_descriptor
    %Mapping{endpoint_id: endpoint_id} = mapping

    keyspace_name = Realm.keyspace_name(realm)

    q =
      IndividualProperty
      |> where(
        device_id: ^device_id,
        interface_id: ^interface_id,
        endpoint_id: ^endpoint_id,
        path: ^path
      )
      |> put_query_prefix(keyspace_name)
      |> select([p], fragment("TTL(?)", p.datetime_value))

    consistency = Consistency.device_info(:read)

    case Repo.fetch_all(q, consistency: consistency) do
      {:ok, []} ->
        {:error, :property_not_set}

      {:ok, [nil]} ->
        {:ok, :no_expiry}

      {:ok, [ttl]} when is_integer(ttl) ->
        expiry_datetime =
          DateTime.utc_now()
          |> DateTime.to_unix()
          |> :erlang.+(ttl)
          |> DateTime.from_unix!()

        {:ok, expiry_datetime}

      {:error, reason} ->
        %InterfaceDescriptor{name: name, major_version: major, minor_version: minor} =
          interface_descriptor

        _ =
          Logger.warning(
            "Could not fetch path #{path} expiry for #{name} v#{major}.#{minor}: #{inspect(reason)}",
            realm: realm,
            tag: "fetch_path_expiry_fail"
          )

        {:error, reason}
    end
  end

  def ack_end_device_deletion(realm_name, device_id) do
    keyspace_name = Realm.keyspace_name(realm_name)

    query =
      from(d in DeletionInProgress,
        prefix: ^keyspace_name,
        where: d.device_id == ^device_id,
        update: [set: [dup_end_ack: true]]
      )

    consistency = Consistency.device_info(:write)

    with {:ok, _} <- Repo.safe_update_all(query, [], consistency: consistency) do
      :ok
    end
  end

  def ack_start_device_deletion(realm_name, device_id) do
    keyspace_name = Realm.keyspace_name(realm_name)

    deletion_in_progress =
      %DeletionInProgress{device_id: device_id}
      |> Ecto.Changeset.change(%{dup_start_ack: true})

    opts = [
      prefix: keyspace_name,
      consistency: Consistency.device_info(:write),
      allow_insert: false,
      allow_stale: true
    ]

    with {:ok, _} <- Repo.safe_update(deletion_in_progress, opts) do
      :ok
    end
  end

  def check_device_deletion_in_progress(realm_name, device_id) do
    keyspace = Realm.keyspace_name(realm_name)

    query =
      from d in DeletionInProgress,
        prefix: ^keyspace,
        where: d.device_id == ^device_id

    consistency = Consistency.device_info(:read)

    case Repo.safe_fetch_one(query, consistency: consistency) do
      {:ok, _item} -> {:ok, true}
      {:error, :not_found} -> {:ok, false}
      {:error, error} -> {:error, error}
    end
  end

  def ensure_replicated_group_information(realm_name, device_id) do
    keyspace = Realm.keyspace_name(realm_name)

    fetch_group_opts = [prefix: keyspace, consistency: Consistency.device_info(:read)]

    store_group_opts = [
      prefix: keyspace,
      consistency: Consistency.device_info(:write),
      allow_insert: false,
      allow_stale: true
    ]

    groups =
      Device
      |> select([d], d.groups)
      |> Repo.fetch(device_id, fetch_group_opts)
      |> case do
        {:ok, groups} -> groups |> Map.keys() |> MapSet.new()
        {:error, :not_found} -> MapSet.new()
      end

    %DeletionInProgress{device_id: device_id}
    |> Ecto.Changeset.change(groups: groups)
    |> Repo.update(store_group_opts)

    :ok
  end

  def retrieve_realms! do
    keyspace_name = Realm.astarte_keyspace_name()
    consistency = Consistency.domain_model(:read)

    Repo.all(Realm, prefix: keyspace_name, consistency: consistency)
  end

  def retrieve_devices_waiting_to_start_deletion!(realm_name) do
    keyspace_name = Realm.keyspace_name(realm_name)
    consistency = Consistency.domain_model(:read)

    Repo.all(DeletionInProgress, prefix: keyspace_name, consistency: consistency)
  end

  @spec normalize_capabilities(nil | Capabilities.t()) :: Capabilities.t()
  defp normalize_capabilities(nil), do: %Capabilities{}

  defp normalize_capabilities(capabilities) do
    nil_keys =
      capabilities
      |> Map.from_struct()
      |> Enum.filter(fn {_key, value} -> value == nil end)
      |> Enum.map(fn {key, nil} -> key end)

    defaults =
      %Capabilities{}
      |> Map.from_struct()
      |> Map.take(nil_keys)

    Map.merge(capabilities, defaults)
  end

  defp maybe_decrypt_shared_secret(_realm, nil), do: {:ok, nil}

  defp maybe_decrypt_shared_secret(realm, %Symmetric{} = shared_secret) do
    decrypt_shared_secret(realm, shared_secret)
  end

  defp decrypt_shared_secret(realm, %Symmetric{k: key_material} = shared_secret)
       when is_binary(key_material) do
    with {:ok, decrypted_key} <-
           Secrets.decrypt_with_kek(realm, key_material) do
      {:ok, %Symmetric{shared_secret | k: decrypted_key}}
    end
  end

  def save_shared_secret(realm, device_id, shared_secret) do
    keyspace_name = Realm.keyspace_name(realm)

    changeset =
      %Device{device_id: device_id}
      |> Ecto.Changeset.change(%{shared_secret: shared_secret})

    opts = [
      prefix: keyspace_name,
      consistency: Consistency.device_info(:write),
      allow_insert: false
    ]

    case Repo.safe_update(changeset, opts) do
      {:ok, _device} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Cannot save shared secret for device #{CoreDevice.encode_device_id(device_id)}: #{inspect(reason)}",
          realm: realm,
          tag: "save_shared_secret_fail"
        )

        {:error, reason}
    end
  end

  def reset_shared_secret(realm, device_id) do
    keyspace_name = Realm.keyspace_name(realm)

    changeset =
      %Device{device_id: device_id}
      |> Ecto.Changeset.change()
      # `change/2` skips values that already match the (empty) struct, so the
      # shared_secret has to be forced in to actually be written as null
      |> Ecto.Changeset.force_change(:shared_secret, nil)

    opts = [
      prefix: keyspace_name,
      consistency: Consistency.device_info(:write),
      allow_insert: false
    ]

    case Repo.safe_update(changeset, opts) do
      {:ok, _device} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Cannot reset shared secret for device #{CoreDevice.encode_device_id(device_id)}: #{inspect(reason)}",
          realm: realm,
          tag: "reset_shared_secret_fail"
        )

        {:error, :db_write_error}
    end
  end

  defp maybe_reset_shared_secret(changeset, clean_session) do
    if clean_session do
      changeset |> Ecto.Changeset.change() |> Ecto.Changeset.force_change(:shared_secret, nil)
    else
      changeset
    end
  end
end
