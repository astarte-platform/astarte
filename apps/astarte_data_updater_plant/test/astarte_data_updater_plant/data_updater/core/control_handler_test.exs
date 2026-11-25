#
# This file is part of Astarte.
#
# Copyright 2025-2026 SECO Mind Srl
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

defmodule Astarte.DataUpdaterPlant.DataUpdater.Core.ControlHandlerTest do
  use Astarte.DataUpdaterPlant.Cases.Data, async: true
  use Astarte.DataUpdaterPlant.Cases.Device

  use Astarte.DataUpdaterPlant.Cases.DataUpdater

  use Mimic

  import ExUnit.CaptureLog

  alias Astarte.DataUpdaterPlant.DataUpdater.Core
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.ControlHandler
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.KeyAgreement.ExchangeFailed
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.KeyAgreement.ExchangeResp
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.KeyAgreement.HandshakeState
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.KeyAgreement.HashOk
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.KeyAgreement.InitExchange
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.KeyAgreement.SecretHash
  alias Astarte.DataUpdaterPlant.DataUpdater.Core.KeyAgreement.SharedSecret
  alias Astarte.DataUpdaterPlant.DataUpdater.Impl
  alias Astarte.DataUpdaterPlant.DataUpdater.PayloadsDecoder
  alias Astarte.DataUpdaterPlant.DataUpdater.Queries
  alias Astarte.DataUpdaterPlant.RPC.VMQPlugin
  alias Astarte.DataUpdaterPlant.RPC.VMQPlugin.ClientMock
  alias Astarte.DataUpdaterPlant.TriggersHandler
  alias Astarte.Secrets
  alias COSE.Keys.Symmetric

  setup do
    Mox.verify_on_exit!()
  end

  setup do
    header = 0
    payload = System.unique_integer() |> to_string()
    decoded_payload = System.unique_integer() |> to_string()
    encoded_payload = <<header::size(32), payload::binary>>

    %{
      header: header,
      payload: payload,
      encoded_payload: encoded_payload,
      decoded_payload: decoded_payload
    }
  end

  setup do
    # gathering telemetry events for the key agreement FSM
    telemetry_handler_ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:astarte, :data_updater_plant, :device_key_agreement, :succeeded],
        [:astarte, :data_updater_plant, :device_key_agreement, :failed],
        [:astarte, :data_updater_plant, :shared_secret_reset_failure]
      ])

    on_exit(fn -> :telemetry.detach(telemetry_handler_ref) end)

    %{telemetry_handler_ref: telemetry_handler_ref}
  end

  setup_all %{state: state, realm_name: realm_name} do
    uninitialized_key_state = %{
      state
      | encrypted_endpoints_key: :uninitialized,
        shared_secret: nil
    }

    init_exchange = InitExchange.new(0)
    init_exchange_payload = InitExchange.cbor_encode(init_exchange)

    p256_init_exchange = InitExchange.new(0, :ecdh_p256_hkdf_sha256_aes_256_gcm)
    p256_init_exchange_payload = InitExchange.cbor_encode(p256_init_exchange)

    exchange_resp_payload = init_exchange |> ExchangeResp.new() |> ExchangeResp.cbor_encode()

    p256_exchange_resp_payload =
      p256_init_exchange |> ExchangeResp.new() |> ExchangeResp.cbor_encode()

    # InitExchange invalid payloads: [seq_num, key_type, cose_key, hkdf_salt]
    invalid_key_type_payload =
      CBOR.encode([
        0,
        99,
        %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)},
        %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)}
      ])

    wrong_okp_key_payload =
      CBOR.encode([
        0,
        0,
        # COSE_Key map with a 16-byte x coordinate instead of the required 32
        %CBOR.Tag{
          tag: :bytes,
          value: CBOR.encode(%{1 => 1, -1 => 4, -2 => :crypto.strong_rand_bytes(16)})
        },
        %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)}
      ])

    wrong_hkdf_salt_payload =
      CBOR.encode([
        0,
        0,
        # valid 32-byte X25519 COSE_Key, so parsing proceeds to the salt check
        %CBOR.Tag{
          tag: :bytes,
          value: CBOR.encode(%{1 => 1, -1 => 4, -2 => :crypto.strong_rand_bytes(32)})
        },
        # 16 bytes instead of the required 32
        %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(16)}
      ])

    # ExchangeResp invalid payload  [seq_num, cose_key] but seq_num is a string
    invalid_exchange_resp_payload =
      CBOR.encode([
        "not_an_integer",
        %CBOR.Tag{
          tag: :bytes,
          value: CBOR.encode(%{1 => 1, -1 => 4, -2 => :crypto.strong_rand_bytes(32)})
        }
      ])

    invalid_cose_key_exchange_resp_payload =
      CBOR.encode([
        0,
        %CBOR.Tag{
          tag: :bytes,
          value: CBOR.encode(%{1 => 1, -1 => 4, -2 => :crypto.strong_rand_bytes(16)})
        }
      ])

    # SecretHash payloads
    shared_secret = :crypto.strong_rand_bytes(32)

    shared_secret_in_state = %Symmetric{
      k: shared_secret,
      alg: :aes_256_gcm
    }

    {:ok, encrypted_secret} = Secrets.encrypt_with_kek(realm_name, shared_secret)

    shared_secret_in_db = %Symmetric{
      k: encrypted_secret,
      alg: :aes_256_gcm
    }

    valid_secret_hash = SecretHash.new(1, shared_secret)
    valid_secret_hash_payload = SecretHash.cbor_encode(valid_secret_hash)

    # Hash derived from a different random secret to simulate a mismatch
    invalid_secret_hash = %SecretHash{seq_num: 1, key_hash: :crypto.strong_rand_bytes(32)}
    invalid_secret_hash_payload = SecretHash.cbor_encode(invalid_secret_hash)

    %{
      state: uninitialized_key_state,
      init_exchange: init_exchange,
      init_exchange_payload: init_exchange_payload,
      p256_init_exchange: p256_init_exchange,
      p256_init_exchange_payload: p256_init_exchange_payload,
      exchange_resp_payload: exchange_resp_payload,
      p256_exchange_resp_payload: p256_exchange_resp_payload,
      invalid_key_type_payload: invalid_key_type_payload,
      wrong_okp_key_payload: wrong_okp_key_payload,
      wrong_hkdf_salt_payload: wrong_hkdf_salt_payload,
      invalid_exchange_resp_payload: invalid_exchange_resp_payload,
      invalid_cose_key_exchange_resp_payload: invalid_cose_key_exchange_resp_payload,
      shared_secret: shared_secret,
      shared_secret_in_state: shared_secret_in_state,
      shared_secret_in_db: shared_secret_in_db,
      valid_secret_hash_payload: valid_secret_hash_payload,
      invalid_secret_hash_payload: invalid_secret_hash_payload
    }
  end

  test "discards messages if discards_messages is enabled", context do
    %{state: state} = context
    state = %{state | discard_messages: true}

    {action, _result, new_state} =
      ControlHandler.handle_control(state, "/producer/properties", <<0, 0, 0, 0>>, 0)

    assert action == :discard
    assert new_state == state
  end

  describe "/emptyCache" do
    test "sets the pending empty cache and acks the message", context do
      %{state: state} = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:ack, _result, _new_state} =
               ControlHandler.handle_control(state, "/emptyCache", "", 0)
    end

    test "executes the empty cache received triggers", context do
      %{state: state} = context
      realm = state.realm
      device_id = state.device_id
      timestamp = 42 * 10_000

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      expect(TriggersHandler, :device_empty_cache_received, fn ^realm, ^device_id, _groups, 42 ->
        :ok
      end)

      assert {:ack, _result, _new_state} =
               ControlHandler.handle_control(state, "/emptyCache", "", timestamp)
    end

    test "does not execute the empty cache received triggers on failure", context do
      %{state: state} = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:error, :reason}
      end)

      expect(Core.Device, :ask_clean_session, fn _state, _timestamp -> {:ok, state} end)
      reject(&TriggersHandler.device_empty_cache_received/4)

      assert {:discard, _result, _new_state, {:continue, _continue_arg}} =
               ControlHandler.handle_control(state, "/emptyCache", "", 0)
    end

    test "does not execute the empty cache received triggers if the pending flag update fails",
         context do
      %{state: state} = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      expect(Queries, :set_pending_empty_cache, fn _realm, _device_id, false ->
        {:error, :database_error}
      end)

      expect(Core.Device, :ask_clean_session, fn _state, _timestamp -> {:ok, state} end)
      reject(&TriggersHandler.device_empty_cache_received/4)

      assert {:discard, _result, _new_state, {:continue, _continue_arg}} =
               ControlHandler.handle_control(state, "/emptyCache", "", 0)
    end

    test "discrads the message if the device session is not found", context do
      %{state: state} = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 0, remote_matches: 0}}
      end)

      expect(Core.Device, :ask_clean_session, fn _state, _timestamp -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "device_session_not_found",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/emptyCache", "", 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end

    test "discards the message if interface loading fails", context do
      %{state: state} = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      interface_name = "com.example.Interface"
      major_version = 1

      expect(Core.Device, :resend_all_properties, fn _state ->
        {:error, {:interface_loading_failed, interface_name, major_version}}
      end)

      expect(Core.Device, :ask_clean_session, fn _state, _timestamp -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "interface_loading_failed",
                                                              metadata,
                                                              _ts ->
        assert metadata == %{
                 "interface" => interface_name,
                 "interface_major_version" => "1"
               }

        :ok
      end)

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(
                 state,
                 "/emptyCache",
                 "",
                 0
               )

      {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end

    test "discards the message if sending properties to the device fails", context do
      %{state: state} = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      expect(Core.Device, :resend_all_properties, fn _state ->
        {:error, :sending_properties_to_interface_failed}
      end)

      expect(Core.Device, :ask_clean_session, fn _state, _timestamp -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "resend_interface_properties_failed",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/emptyCache", "", 0)

      {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end

    test "discards the message for other errors", context do
      %{state: state} = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:error, :reason}
      end)

      expect(Core.Device, :ask_clean_session, fn _state, _timestamp -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "empty_cache_error",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/emptyCache", "", 0)

      {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end

    test "resets the shared secret saved in state", context do
      %{state: state} = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      key = :crypto.strong_rand_bytes(32)

      shared_secret = %Symmetric{
        k: key,
        alg: :aes_256_gcm
      }

      state_with_key = %{
        state
        | encrypted_endpoints_key: {:established, %{shared_secret: key}},
          shared_secret: shared_secret
      }

      assert {:ack, _result, new_state} =
               ControlHandler.handle_control(state_with_key, "/emptyCache", "", 0)

      assert %{encrypted_endpoints_key: :uninitialized, shared_secret: nil} = new_state
    end
  end

  describe "/producer/properties" do
    test "prunes all device properties with payload = <<0, 0, 0, 0>>", context do
      %{state: state} = context

      expect(Core.Device, :prune_device_properties, fn _state, "", _timestamp -> :ok end)

      {action, _result, new_state} =
        ControlHandler.handle_control(state, "/producer/properties", <<0, 0, 0, 0>>, 0)

      assert action == :ack
      assert new_state.total_received_msgs > state.total_received_msgs
    end

    test "prunes the device properties with the deflated zlib payload", context do
      %{
        state: state,
        payload: payload,
        encoded_payload: encoded_payload,
        decoded_payload: decoded_payload
      } = context

      expect(Core.Device, :prune_device_properties, fn _state, ^decoded_payload, _timestamp ->
        :ok
      end)

      expect(PayloadsDecoder, :safe_inflate, fn ^payload -> {:ok, decoded_payload} end)

      {action, _result, new_state} =
        ControlHandler.handle_control(state, "/producer/properties", encoded_payload, 0)

      assert action == :ack
      assert new_state.total_received_msgs > state.total_received_msgs
    end

    test "asks a clean session for invalid zlib payload", context do
      %{
        state: state,
        payload: payload,
        encoded_payload: encoded_payload
      } = context

      expect(Core.Device, :ask_clean_session, fn _state, _timestamp -> {:ok, state} end)
      expect(PayloadsDecoder, :safe_inflate, fn ^payload -> :error end)

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/producer/properties", encoded_payload, 0)

      {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end
  end

  test "unexpected messages are discarded and the device is asked a clean session", context do
    %{state: state} = context

    expect(Core.Device, :ask_clean_session, fn state, _timestamp -> {:ok, state} end)

    expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                            "unexpected_control_message",
                                                            _meta,
                                                            _ts ->
      :ok
    end)

    assert {{action, _result, new_state, {:continue, continue_arg}}, log} =
             with_log(fn ->
               ControlHandler.handle_control(state, "/invalid/path", <<>>, 0)
             end)

    {:ok, new_state} = Impl.handle_continue(continue_arg, new_state)

    assert action == :discard
    assert log =~ "Unexpected control"
    assert new_state.total_received_msgs > state.total_received_msgs
  end

  describe "/keyAgreement/0" do
    test "acks a valid CBOR InitExchange payload and increments message counters",
         context do
      %{
        state: state,
        init_exchange_payload: payload,
        telemetry_handler_ref: telemetry_handler_ref
      } = context

      expect(VMQPlugin, :publish, 1, fn topic, _payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{state.realm}/#{encoded_device_id}/control/keyAgreement/1"
        assert qos == 2

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:ack, :ok, new_state} =
               ControlHandler.handle_control(state, "/keyAgreement/0", payload, 0)

      assert new_state.total_received_msgs == state.total_received_msgs + 1

      assert new_state.total_received_bytes ==
               state.total_received_bytes + byte_size(payload) + byte_size("/keyAgreement/0")

      assert {:established, %{shared_secret: secret}} =
               new_state.encrypted_endpoints_key

      assert new_state.shared_secret == %Symmetric{alg: :aes_256_gcm, k: secret}

      # ensure shared secret has been written to db
      assert %{shared_secret: %Symmetric{alg: :aes_256_gcm, k: ^secret}} =
               Queries.get_device_status(state.realm, state.device_id)

      realm = state.realm
      # telemetry event is emitted notifying successful establishment of shared key
      assert_received {[:astarte, :data_updater_plant, :device_key_agreement, :succeeded],
                       ^telemetry_handler_ref, %{}, %{realm: ^realm}}
    end

    test "acks a valid CBOR InitExchange payload with a P-256 key", context do
      %{state: state, p256_init_exchange_payload: payload} = context

      expect(VMQPlugin, :publish, 1, fn topic, _payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{state.realm}/#{encoded_device_id}/control/keyAgreement/1"
        assert qos == 2

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:ack, :ok, new_state} =
               ControlHandler.handle_control(state, "/keyAgreement/0", payload, 0)

      assert new_state.total_received_msgs == state.total_received_msgs + 1

      assert new_state.total_received_bytes ==
               state.total_received_bytes + byte_size(payload) + byte_size("/keyAgreement/0")

      assert {:established, %{shared_secret: _}} =
               new_state.encrypted_endpoints_key
    end

    test "discards the message if discard_messages is set", context do
      %{state: state} = context

      state = %{state | discard_messages: true}

      assert {:discard, _result, ^state} =
               ControlHandler.handle_control(state, "/keyAgreement/0", <<1>>, 0)
    end

    test "discards and asks a clean session when a handshake is already established",
         context do
      %{state: state, init_exchange_payload: payload} = context

      state = %{
        state
        | encrypted_endpoints_key: {:established, %{shared_secret: :crypto.strong_rand_bytes(32)}}
      }

      expect(Core.Device, :ask_clean_session, fn _state, _ts -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "key_agreement_transition_error",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      expect(VMQPlugin, :publish, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{state.realm}/#{encoded_device_id}/control/keyAgreement/4"
        assert qos == 2

        assert {:ok,
                %ExchangeFailed{reason: :unprocessable_entity, error_msg: "invalid transition"}} =
                 ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:discard, _result, new_state, {:continue, continue_arg}}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/0", payload, 0)
               end)

      assert log =~ "State machine transition failed: :unprocessable_entity - invalid transition"
      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end
  end

  describe "/keyAgreement/0 - invalid payloads" do
    setup context do
      %{state: state} = context

      expect(Core.Device, :ask_clean_session, fn _state, _ts -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "key_agreement_error",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      expect(VMQPlugin, :publish, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{state.realm}/#{encoded_device_id}/control/keyAgreement/4"
        assert qos == 2

        assert {:ok, %ExchangeFailed{seq_num: 0}} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      :ok
    end

    test "discards a payload whose key_type integer is not a supported suite", context do
      %{
        state: state,
        invalid_key_type_payload: payload,
        telemetry_handler_ref: telemetry_handler_ref
      } =
        context

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/keyAgreement/0", payload, 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)

      realm = state.realm

      assert_receive {[:astarte, :data_updater_plant, :device_key_agreement, :failed],
                      ^telemetry_handler_ref, %{},
                      %{realm: ^realm, reason: :unprocessable_entity}}
    end

    test "discards a payload with a wrong-size OKP public key", context do
      %{
        state: state,
        wrong_okp_key_payload: payload,
        telemetry_handler_ref: telemetry_handler_ref
      } =
        context

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/keyAgreement/0", payload, 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)

      realm = state.realm

      assert_received {[:astarte, :data_updater_plant, :device_key_agreement, :failed],
                       ^telemetry_handler_ref, %{}, %{realm: ^realm, reason: :invalid_argument}}
    end

    test "discards a payload with a wrong-size HKDF salt", context do
      %{state: state, wrong_hkdf_salt_payload: payload} = context

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/keyAgreement/0", payload, 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end

    test "discards a valid CBOR payload that is not a 4-element list", context do
      %{state: state} = context

      # CBOR-valid but wrong structure, hits the parse(_) fallback
      payload = CBOR.encode(%{"key_type" => 0})

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/keyAgreement/0", payload, 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end

    test "discards a non-CBOR binary payload", context do
      %{state: state} = context

      payload = <<0xFF, 0xFE, 0x00, 0x01>>

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/keyAgreement/0", payload, 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end
  end

  describe "/keyAgreement/1" do
    test "acks a valid CBOR ExchangeResp payload and increments message counters",
         context do
      %{state: state, exchange_resp_payload: payload, init_exchange: init_exchange} = context

      # Inject the expected key agreement state for validation
      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{
               init_exchange: init_exchange,
               key_type: :ecdh_x25519_hkdf_sha256_aes_256_gcm
             }}
      }

      symmetric_key = %Symmetric{alg: :aes_256_gcm, k: :crypto.strong_rand_bytes(32)}
      expect(SharedSecret, :derive, fn _init_exchange, _exchange_resp -> {:ok, symmetric_key} end)

      assert {:ack, :ok, new_state} =
               ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)

      assert new_state.total_received_msgs == state.total_received_msgs + 1

      assert new_state.total_received_bytes ==
               state.total_received_bytes + byte_size(payload) + byte_size("/keyAgreement/1")

      assert {:established, %{shared_secret: secret}} =
               new_state.encrypted_endpoints_key

      assert secret == symmetric_key.k
      assert new_state.shared_secret == symmetric_key

      assert %{shared_secret: ^symmetric_key} =
               Queries.get_device_status(state.realm, state.device_id)
    end

    test "acks a valid CBOR ExchangeResp payload with a P-256 key", context do
      %{state: state, p256_exchange_resp_payload: payload, p256_init_exchange: p256_init_exchange} =
        context

      # Inject the expected key agreement state for validation
      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{
               init_exchange: p256_init_exchange,
               key_type: :ecdh_p256_hkdf_sha256_aes_256_gcm
             }}
      }

      symmetric_key = %Symmetric{alg: :aes_256_gcm, k: :crypto.strong_rand_bytes(32)}
      expect(SharedSecret, :derive, fn _init_exchange, _exchange_resp -> {:ok, symmetric_key} end)

      assert {:ack, :ok, new_state} =
               ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)

      assert new_state.total_received_msgs == state.total_received_msgs + 1

      assert new_state.total_received_bytes ==
               state.total_received_bytes + byte_size(payload) + byte_size("/keyAgreement/1")

      assert {:established, %{shared_secret: _}} =
               new_state.encrypted_endpoints_key
    end

    test "discards the message if discard_messages is set", context do
      %{state: state} = context

      state = %{state | discard_messages: true}

      assert {:discard, _result, ^state} =
               ControlHandler.handle_control(state, "/keyAgreement/1", <<1>>, 0)
    end
  end

  describe "/keyAgreement/1 - errors" do
    test "logs a warning and leaves the state untouched if no handshake was started",
         context do
      %{state: state} = context

      assert {{:ack, :ok, ^state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/1", <<1>>, 0)
               end)

      assert log =~ "Unexpected response received."
    end

    test "sends ExchangeFailed and transitions to :failed when the payload is invalid",
         context do
      %{
        state: state,
        invalid_exchange_resp_payload: payload,
        init_exchange: init_exchange
      } = context

      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{init_exchange: init_exchange, key_type: :ecdh_x25519_hkdf_sha256_aes_256_gcm}}
      }

      expect(VMQPlugin, :publish, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{state.realm}/#{encoded_device_id}/control/keyAgreement/4"
        assert qos == 2

        assert {:ok, %ExchangeFailed{reason: :invalid_argument, error_msg: "invalid payload"}} =
                 ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)
               end)

      assert log =~ "[keyAgreement/1] Processing failed: :invalid_argument - invalid payload"

      assert {:failed, :invalid_argument} = new_state.encrypted_endpoints_key
      assert new_state.total_received_msgs == state.total_received_msgs + 1

      assert new_state.total_received_bytes ==
               state.total_received_bytes + byte_size(payload) + byte_size("/keyAgreement/1")
    end

    test "sends ExchangeFailed and transitions to :failed when the COSE key is invalid",
         context do
      %{
        state: state,
        invalid_cose_key_exchange_resp_payload: payload,
        init_exchange: init_exchange
      } = context

      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{init_exchange: init_exchange, key_type: :ecdh_x25519_hkdf_sha256_aes_256_gcm}}
      }

      expect(VMQPlugin, :publish, fn _topic, payload_bytes, _qos ->
        assert {:ok, %ExchangeFailed{reason: :invalid_argument, error_msg: "invalid COSE key"}} =
                 ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)
               end)

      assert log =~ "[keyAgreement/1] Processing failed: :invalid_argument - invalid COSE key"
      assert {:failed, :invalid_argument} = new_state.encrypted_endpoints_key
      assert new_state.shared_secret == nil
    end

    test "sends ExchangeFailed and transitions to :failed when the key type does not match",
         context do
      # A valid X25519 ExchangeResp, sent while Astarte expects P-256
      %{
        state: state,
        exchange_resp_payload: payload,
        p256_init_exchange: p256_init_exchange
      } = context

      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{init_exchange: p256_init_exchange, key_type: :ecdh_p256_hkdf_sha256_aes_256_gcm}}
      }

      expect(VMQPlugin, :publish, fn _topic, payload_bytes, _qos ->
        assert {:ok,
                %ExchangeFailed{
                  reason: :unprocessable_entity,
                  error_msg: "unsupported key type"
                }} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)
               end)

      assert log =~
               "[keyAgreement/1] Processing failed: :unprocessable_entity - unsupported key type"

      assert {:failed, :unprocessable_entity} = new_state.encrypted_endpoints_key
      assert new_state.shared_secret == nil
    end

    test "sends ExchangeFailed and transitions to :failed when the keys are of mismatched suites",
         context do
      %{
        state: state,
        exchange_resp_payload: payload,
        p256_init_exchange: p256_init_exchange
      } = context

      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{init_exchange: p256_init_exchange, key_type: :ecdh_x25519_hkdf_sha256_aes_256_gcm}}
      }

      expect(VMQPlugin, :publish, fn _topic, payload_bytes, _qos ->
        assert {:ok,
                %ExchangeFailed{
                  reason: :unprocessable_entity,
                  error_msg: "unsupported or mismatched key"
                }} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)
               end)

      assert log =~
               "[keyAgreement/1] Processing failed: :unprocessable_entity - unsupported or mismatched key"

      assert {:failed, :unprocessable_entity} = new_state.encrypted_endpoints_key
      assert new_state.shared_secret == nil
    end

    test "sends ExchangeFailed with a generic message when derivation fails for an unexpected reason",
         context do
      %{
        state: state,
        exchange_resp_payload: payload,
        init_exchange: init_exchange
      } = context

      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{init_exchange: init_exchange, key_type: :ecdh_x25519_hkdf_sha256_aes_256_gcm}}
      }

      expect(SharedSecret, :derive, fn _init_exchange, _exchange_resp ->
        {:error, :unprocessable_entity, "key derivation failed"}
      end)

      expect(VMQPlugin, :publish, fn _topic, payload_bytes, _qos ->
        assert {:ok,
                %ExchangeFailed{
                  reason: :unprocessable_entity,
                  error_msg: "key derivation failed"
                }} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)
               end)

      assert log =~
               "[keyAgreement/1] Processing failed: :unprocessable_entity - key derivation failed"

      assert {:failed, :unprocessable_entity} = new_state.encrypted_endpoints_key
      assert new_state.shared_secret == nil
    end

    test "sends ExchangeFailed with a generic message when the handshake state transition unexpectedly fails",
         context do
      %{
        state: state,
        exchange_resp_payload: payload,
        init_exchange: init_exchange
      } = context

      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{init_exchange: init_exchange, key_type: :ecdh_x25519_hkdf_sha256_aes_256_gcm}}
      }

      symmetric_key = %Symmetric{alg: :aes_256_gcm, k: :crypto.strong_rand_bytes(32)}
      expect(SharedSecret, :derive, fn _init_exchange, _exchange_resp -> {:ok, symmetric_key} end)

      expect(HandshakeState, :transition, fn _current_state, {:handshake_completed, _secret} ->
        {:error, :internal_server_error, "unexpected error"}
      end)

      expect(VMQPlugin, :publish, fn _topic, payload_bytes, _qos ->
        assert {:ok,
                %ExchangeFailed{
                  reason: :internal_server_error,
                  error_msg: "unexpected error"
                }} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)
               end)

      assert log =~
               "[keyAgreement/1] Processing failed: :internal_server_error - unexpected error"

      assert {:failed, :internal_server_error} = new_state.encrypted_endpoints_key
      assert new_state.shared_secret == nil
    end
  end

  describe "send_exchange_resp/3" do
    setup context do
      %{state: state} = context
      {:ok, realm: state.realm, device_id: state.device_id}
    end

    test "publishes a well-formed CBOR ExchangeResp (X25519) and returns the message",
         context do
      %{realm: realm, device_id: device_id, init_exchange: init_exchange} = context

      expect(VMQPlugin, :publish, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(device_id)

        assert topic == "#{realm}/#{encoded_device_id}/control/keyAgreement/1"
        assert qos == 2

        assert {:ok, decoded} =
                 ExchangeResp.cbor_decode(
                   payload_bytes,
                   :ecdh_x25519_hkdf_sha256_aes_256_gcm
                 )

        assert decoded.seq_num == init_exchange.seq_num

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:ok, %ExchangeResp{} = msg} =
               ControlHandler.send_exchange_resp(realm, device_id, init_exchange)

      assert msg.seq_num == init_exchange.seq_num
      assert %COSE.Keys.OKP{} = msg.public_key
    end

    test "publishes a well-formed CBOR ExchangeResp (P-256) and returns the message",
         context do
      %{realm: realm, device_id: device_id, p256_init_exchange: init_exchange} = context

      expect(VMQPlugin, :publish, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(device_id)

        assert topic == "#{realm}/#{encoded_device_id}/control/keyAgreement/1"
        assert qos == 2

        assert {:ok, decoded} =
                 ExchangeResp.cbor_decode(
                   payload_bytes,
                   :ecdh_p256_hkdf_sha256_aes_256_gcm
                 )

        assert decoded.seq_num == init_exchange.seq_num

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:ok, %ExchangeResp{} = msg} =
               ControlHandler.send_exchange_resp(realm, device_id, init_exchange)

      assert msg.seq_num == init_exchange.seq_num
      assert %COSE.Keys.ECC{} = msg.public_key
    end

    test "returns {:error, :session_not_found} when the device has no active session",
         context do
      %{realm: realm, device_id: device_id, init_exchange: init_exchange} = context

      expect(VMQPlugin, :publish, fn _topic, _payload, _qos ->
        {:ok, %{local_matches: 0, remote_matches: 0}}
      end)

      assert {:error, :session_not_found} =
               ControlHandler.send_exchange_resp(realm, device_id, init_exchange)
    end

    test "returns {:error, reason} on VMQ publish failure", context do
      %{realm: realm, device_id: device_id, init_exchange: init_exchange} = context

      expect(VMQPlugin, :publish, fn _topic, _payload, _qos -> {:error, :transport_failure} end)

      assert {:error, :transport_failure} =
               ControlHandler.send_exchange_resp(realm, device_id, init_exchange)
    end
  end

  describe "/keyAgreement/2" do
    setup context do
      established_key_state =
        {:established, %{shared_secret: context.shared_secret}}

      established_state = %{
        context.state
        | encrypted_endpoints_key: established_key_state,
          shared_secret: %Symmetric{
            k: context.shared_secret,
            alg: :aes_256_gcm
          }
      }

      %{established_state: established_state}
    end

    test "acks a valid SecretHash payload and sends HashOk when hashes match", context do
      %{
        established_state: state,
        valid_secret_hash_payload: payload
      } = context

      # Expect exactly 1 publish for the HashOk message
      expect(VMQPlugin, :publish, 1, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{state.realm}/#{encoded_device_id}/control/keyAgreement/3"
        assert qos == 2

        # Assert the HashOk payload carries the seq_num (1) of the associated SecretHash
        assert {:ok, %HashOk{seq_num: 1}} = HashOk.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:ack, :ok, new_state} =
               ControlHandler.handle_control(state, "/keyAgreement/2", payload, 0)

      assert new_state.total_received_msgs == state.total_received_msgs + 1

      assert new_state.total_received_bytes ==
               state.total_received_bytes + byte_size(payload) + byte_size("/keyAgreement/2")

      # The state should remain untouched
      assert {:established, _} = new_state.encrypted_endpoints_key
    end

    test "discards payload and logs an error if the CBOR structure is invalid", context do
      %{state: state} = context

      # Corrupted/invalid payload
      payload = <<0xFF, 0xFE, 0x00>>

      expect(Core.Device, :ask_clean_session, fn _state, _ts -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "secret_hash_error",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/keyAgreement/2", payload, 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end

    test "logs error and acks message if sending HashOk fails", context do
      %{
        established_state: state,
        valid_secret_hash_payload: payload
      } = context

      # 2 publishes: 1 HashOk (fails) + 1 ExchangeFailed (best-effort error notification)
      expect(VMQPlugin, :publish, fn _topic, _payload_bytes, _qos ->
        {:error, :transport_failure}
      end)

      expect(VMQPlugin, :publish, fn _topic, _payload_bytes, _qos ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, ^state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/2", payload, 0)
               end)

      assert log =~ "Failed to process SecretHash: :transport_failure"
    end

    test "logs error and acks message if sending HashOk fails due to missing session", context do
      %{
        established_state: state,
        valid_secret_hash_payload: payload
      } = context

      # 2 publishes: 1 HashOk (session not found) + 1 ExchangeFailed (best-effort notification)
      expect(VMQPlugin, :publish, fn _topic, _payload_bytes, _qos ->
        {:ok, %{local_matches: 0, remote_matches: 0}}
      end)

      expect(VMQPlugin, :publish, fn _topic, _payload_bytes, _qos ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, ^state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/2", payload, 0)
               end)

      assert log =~ "Failed to process SecretHash: :session_not_found"
    end

    test "sends ExchangeFailed with :hash_mismatch and acks when hashes do not match",
         context do
      %{
        established_state: state,
        invalid_secret_hash_payload: payload,
        telemetry_handler_ref: telemetry_handler_ref
      } = context

      realm = state.realm

      expect(VMQPlugin, :publish, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{realm}/#{encoded_device_id}/control/keyAgreement/4"
        assert qos == 2

        assert {:ok,
                %ExchangeFailed{
                  reason: :hash_mismatch,
                  error_msg: "hash comparison failed"
                }} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/2", payload, 0)
               end)

      assert log =~ "[keyAgreement/2] SecretHash mismatch."

      assert_received {[:astarte, :data_updater_plant, :device_key_agreement, :failed],
                       ^telemetry_handler_ref, %{}, %{realm: ^realm, reason: :hash_mismatch}}

      # key has been reset
      assert new_state.encrypted_endpoints_key == :uninitialized
      assert new_state.shared_secret == nil
    end

    test "logs when the device is offline and cannot receive the ExchangeFailed notification",
         context do
      %{
        established_state: state,
        invalid_secret_hash_payload: payload
      } = context

      expect(VMQPlugin, :publish, fn _topic, _payload_bytes, _qos ->
        {:ok, %{local_matches: 0, remote_matches: 0}}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/2", payload, 0)
               end)

      assert log =~ "Could not deliver ExchangeFailed"
      assert log =~ "device session not found"

      assert new_state.encrypted_endpoints_key == :uninitialized
      assert new_state.shared_secret == nil
    end

    test "logs when publishing the ExchangeFailed notification fails", context do
      %{
        established_state: state,
        invalid_secret_hash_payload: payload
      } = context

      expect(VMQPlugin, :publish, fn _topic, _payload_bytes, _qos ->
        {:error, :transport_failure}
      end)

      assert {{:ack, :ok, new_state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/2", payload, 0)
               end)

      assert log =~ "Could not deliver ExchangeFailed"
      assert log =~ ":transport_failure"

      assert new_state.encrypted_endpoints_key == :uninitialized
      assert new_state.shared_secret == nil
    end

    test "sends ExchangeFailed when no shared secret has been established yet", context do
      %{state: state, valid_secret_hash_payload: payload} = context

      expect(VMQPlugin, :publish, fn _topic, payload_bytes, _qos ->
        assert {:ok,
                %ExchangeFailed{
                  seq_num: _seq_num,
                  reason: :unprocessable_entity,
                  error_msg: "no shared secret established"
                }} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:ack, :ok, ^state}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/2", payload, 0)
               end)

      assert log =~ "[keyAgreement/2] No shared secret established."
    end
  end

  describe "/keyAgreement/3" do
    setup do
      valid_hash_ok = %HashOk{seq_num: 1}
      valid_hash_ok_payload = HashOk.cbor_encode(valid_hash_ok)
      invalid_hash_ok_payload = CBOR.encode([-1])

      %{
        valid_hash_ok_payload: valid_hash_ok_payload,
        invalid_hash_ok_payload: invalid_hash_ok_payload
      }
    end

    test "acks a valid HashOk payload, updates state, and increments message counters", context do
      %{state: state, valid_hash_ok_payload: payload} = context

      # Inject the expected established key state before receiving HashOk
      established_state = %{
        state
        | encrypted_endpoints_key: {:established, %{shared_secret: :crypto.strong_rand_bytes(32)}}
      }

      assert {:ack, :ok, new_state} =
               ControlHandler.handle_control(established_state, "/keyAgreement/3", payload, 0)

      # Ensure it correctly transitioned/stayed in the established state
      assert {:established, _} = new_state.encrypted_endpoints_key
      assert new_state.total_received_msgs == established_state.total_received_msgs + 1

      assert new_state.total_received_bytes ==
               established_state.total_received_bytes + byte_size(payload) +
                 byte_size("/keyAgreement/3")
    end

    test "discards the message if discard_messages is set", context do
      %{state: state, valid_hash_ok_payload: payload} = context

      state = %{state | discard_messages: true}

      assert {:discard, :discard_messages, ^state} =
               ControlHandler.handle_control(state, "/keyAgreement/3", payload, 0)
    end

    test "discards payload and logs an error if the CBOR structure is invalid", context do
      %{state: state, invalid_hash_ok_payload: payload} = context

      expect(Core.Device, :ask_clean_session, fn _state, _ts -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "hash_ok_error",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      expect(VMQPlugin, :publish, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{state.realm}/#{encoded_device_id}/control/keyAgreement/4"
        assert qos == 2

        assert {:ok, %ExchangeFailed{seq_num: 0}} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/keyAgreement/3", payload, 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end

    test "discards and asks a clean session when no handshake has been established yet",
         context do
      %{state: state, valid_hash_ok_payload: payload} = context

      expect(Core.Device, :ask_clean_session, fn _state, _ts -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "key_agreement_transition_error",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      expect(VMQPlugin, :publish, fn topic, payload_bytes, qos ->
        encoded_device_id = Astarte.Core.Device.encode_device_id(state.device_id)

        assert topic == "#{state.realm}/#{encoded_device_id}/control/keyAgreement/4"
        assert qos == 2

        assert {:ok,
                %ExchangeFailed{
                  seq_num: 1,
                  reason: :unprocessable_entity,
                  error_msg: "invalid transition"
                }} = ExchangeFailed.cbor_decode(payload_bytes)

        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {{:discard, _result, new_state, {:continue, continue_arg}}, log} =
               with_log(fn ->
                 ControlHandler.handle_control(state, "/keyAgreement/3", payload, 0)
               end)

      assert log =~
               "[keyAgreement/3] State transition failed: :unprocessable_entity - invalid transition"

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end
  end

  describe "/keyAgreement/4" do
    setup do
      {:ok, valid_exchange_failed} = ExchangeFailed.new(0, :hash_mismatch, "hash did not match")
      valid_exchange_failed_payload = ExchangeFailed.cbor_encode(valid_exchange_failed)

      # An invalid payload: 3 fields but error_code is a string instead of an integer
      invalid_exchange_failed_payload = CBOR.encode([0, "not_an_integer", "msg"])

      %{
        valid_exchange_failed: valid_exchange_failed,
        valid_exchange_failed_payload: valid_exchange_failed_payload,
        invalid_exchange_failed_payload: invalid_exchange_failed_payload
      }
    end

    test "acks a valid ExchangeFailed payload, updates state to failed, and increments counters",
         context do
      %{
        state: state,
        valid_exchange_failed_payload: payload,
        telemetry_handler_ref: telemetry_handler_ref
      } = context

      # Inject a handshake_started state so we can transition from it
      state = %{
        state
        | encrypted_endpoints_key: {:handshake_started, %{}}
      }

      assert {:ack, :ok, new_state} =
               ControlHandler.handle_control(state, "/keyAgreement/4", payload, 0)

      # Ensure it correctly transitioned to the failed state with the exact reason
      assert {:failed, :hash_mismatch} = new_state.encrypted_endpoints_key
      assert new_state.shared_secret == nil

      assert new_state.total_received_msgs == state.total_received_msgs + 1

      assert new_state.total_received_bytes ==
               state.total_received_bytes + byte_size(payload) + byte_size("/keyAgreement/4")

      realm = state.realm

      assert_received {[:astarte, :data_updater_plant, :device_key_agreement, :failed],
                       ^telemetry_handler_ref, %{}, %{realm: ^realm, reason: :hash_mismatch}}
    end

    test "resets the shared secret if already established", context do
      %{
        state: state,
        valid_exchange_failed_payload: payload
      } = context

      # mock an established shared secret
      key = :crypto.strong_rand_bytes(32)

      shared_secret = %Symmetric{
        k: key,
        alg: :aes_256_gcm
      }

      state_with_key = %{
        state
        | encrypted_endpoints_key: {:established, %{shared_secret: key}},
          shared_secret: shared_secret
      }

      assert {:ack, :ok, new_state} =
               ControlHandler.handle_control(state_with_key, "/keyAgreement/4", payload, 0)

      # secret has been cleared
      assert new_state.encrypted_endpoints_key == {:failed, :hash_mismatch}
      assert new_state.shared_secret == nil
    end

    test "discards the message if discard_messages is set", context do
      %{state: state, valid_exchange_failed_payload: payload} = context

      state = %{state | discard_messages: true}

      assert {:discard, :discard_messages, ^state} =
               ControlHandler.handle_control(state, "/keyAgreement/4", payload, 0)
    end

    test "discards payload and logs an error if the CBOR structure is invalid", context do
      %{state: state, invalid_exchange_failed_payload: payload} = context

      expect(Core.Device, :ask_clean_session, fn _state, _ts -> {:ok, state} end)

      expect(Core.Trigger, :execute_device_error_triggers, fn _state,
                                                              "exchange_failed_error",
                                                              _meta,
                                                              _ts ->
        :ok
      end)

      assert {:discard, _result, new_state, {:continue, continue_arg}} =
               ControlHandler.handle_control(state, "/keyAgreement/4", payload, 0)

      assert {:ok, _} = Impl.handle_continue(continue_arg, new_state)
    end
  end

  describe "device shared secret DB cleanup" do
    setup %{
      realm_name: realm_name,
      astarte_instance_id: astarte_instance_id,
      state: state,
      shared_secret: shared_secret,
      shared_secret_in_state: shared_secret_in_state,
      shared_secret_in_db: shared_secret_in_db
    } do
      device_id = Astarte.Core.Device.random_device_id()

      on_exit(fn ->
        setup_database_access(astarte_instance_id)
        remove_device(device_id, realm_name)
      end)

      insert_device(device_id, realm_name, shared_secret: shared_secret_in_db)

      device_state_with_key = %{
        state
        | device_id: device_id,
          introspection: %{},
          interfaces: %{},
          interface_ids_to_name: %{},
          interfaces_by_expiry: [],
          mappings: %{},
          encrypted_endpoints_key: HandshakeState.restore(shared_secret),
          shared_secret: shared_secret_in_state
      }

      %{state: device_state_with_key}
    end

    test "is triggered upon receiving an emptyCache message", context do
      %{
        realm_name: realm_name,
        state: state
      } = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:ack, :ok, _state} = ControlHandler.handle_control(state, "/emptyCache", "", 0)

      assert %{shared_secret: nil, encrypted_endpoints_key: :uninitialized} =
               Queries.get_device_status(realm_name, state.device_id)
    end

    test "is triggered when a InitExchange procedure fails", context do
      %{
        realm_name: realm_name,
        state: state,
        p256_exchange_resp_payload: payload
      } = context

      state = %{
        state
        | encrypted_endpoints_key:
            {:handshake_started,
             %{
               key_type: :ecdh_p256_hkdf_sha256_aes_256_gcm,
               init_exchange: %{}
             }}
      }

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      expect(SharedSecret, :derive, fn _, _ ->
        {:error, :unprocessable_entity, "Long live Astarte Open Source!"}
      end)

      assert {:ack, :ok, _state} =
               ControlHandler.handle_control(state, "/keyAgreement/1", payload, 0)

      assert %{shared_secret: nil, encrypted_endpoints_key: :uninitialized} =
               Queries.get_device_status(realm_name, state.device_id)
    end

    test "is triggered when hash mismatch is detected", context do
      %{
        realm_name: realm_name,
        state: state,
        invalid_secret_hash_payload: invalid_hash_payload
      } = context

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      assert {:ack, :ok, _state} =
               ControlHandler.handle_control(state, "/keyAgreement/2", invalid_hash_payload, 0)

      assert %{shared_secret: nil, encrypted_endpoints_key: :uninitialized} =
               Queries.get_device_status(realm_name, state.device_id)
    end

    test "is triggered upon receiving a ExchangeFailed message", context do
      %{
        realm_name: realm_name,
        state: state
      } = context

      {:ok, exchange_failed_msg} = ExchangeFailed.new(0, :internal_server_error, "random failure")
      exchange_failed_payload = ExchangeFailed.cbor_encode(exchange_failed_msg)

      assert {:ack, :ok, _state} =
               ControlHandler.handle_control(state, "/keyAgreement/4", exchange_failed_payload, 0)

      assert %{shared_secret: nil, encrypted_endpoints_key: :uninitialized} =
               Queries.get_device_status(realm_name, state.device_id)
    end

    test "may generate an error upon DB operation failure but device does not get disconnected",
         context do
      %{
        realm_name: realm_name,
        state: state,
        telemetry_handler_ref: telemetry_handler_ref
      } = context

      %{shared_secret: original_secret} =
        Queries.get_device_status(realm_name, state.device_id)

      assert original_secret != nil

      Mox.expect(ClientMock, :publish, fn _data ->
        {:ok, %{local_matches: 1, remote_matches: 0}}
      end)

      expect(Queries, :reset_shared_secret, fn _realm_name, _device_id ->
        {:error, :db_write_error}
      end)

      reject(&Core.Device.ask_clean_session/2)

      assert {:ack, :ok, _state} = ControlHandler.handle_control(state, "/emptyCache", "", 0)

      assert %{shared_secret: ^original_secret} =
               Queries.get_device_status(realm_name, state.device_id)

      assert_received {[:astarte, :data_updater_plant, :shared_secret_reset_failure],
                       ^telemetry_handler_ref, %{},
                       %{realm: ^realm_name, reason: :db_write_error}}
    end
  end
end
