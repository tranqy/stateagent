defmodule Stateagent.Browser.Broker do
  @moduledoc """
  Stateagent-owned coordinator for ephemeral browser executors.

  The broker owns authentication, connection generations, leases, deadlines and
  request outcomes. Firefox tab ids never leave the executor wire evidence and
  are never used as durable identities.

  Credentials and pairing codes are hashed in the calling process. A crash report
  or exit reason prints the call's message, so plaintext must not be in it.
  """

  use GenServer

  alias Stateagent.Browser.{
    Artifacts,
    CredentialStore,
    ImageEvidence,
    Operations,
    PermissionPolicy,
    Protocol,
    WireEvidence
  }

  alias Stateagent.Events

  require Logger

  @pairing_ttl_ms 120_000
  @credential_bytes 32

  # Anyone can cause a rejection, so only this many are recorded per window. The
  # rest are counted and logged when the window ends.
  @rejection_window_ms 60_000
  @max_rejection_events 10

  @down_retry_ms 1_000

  # A caller waits one second past its deadline, so this leaves time to answer it.
  @deadline_retry_ms 250

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  def issue_pairing(server \\ __MODULE__, opts \\ []),
    do: GenServer.call(server, {:issue_pairing, Keyword.get(opts, :ttl_ms, @pairing_ttl_ms)})

  # Validating here keeps unauthenticated payloads from occupying the broker.
  def connect(server \\ __MODULE__, auth, transport, hello) do
    with {:ok, %{"kind" => "hello"} = hello} <- Protocol.validate(hello),
         {:ok, connection} <-
           GenServer.call(server, {:connect, auth_digest(auth), transport, hello}) do
      {:ok, Map.update!(connection, :credential, &(&1 || auth["credential"]))}
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _ -> {:error, :unauthorized}
    end
  end

  def disconnect(server \\ __MODULE__, host_id, generation),
    do: GenServer.call(server, {:disconnect, host_id, generation})

  def request(server \\ __MODULE__, session_id, host_id, operation, params, opts \\ []),
    do:
      GenServer.call(
        server,
        {:request, session_id, host_id, operation, params, opts},
        call_timeout(opts)
      )

  def receive_envelope(server \\ __MODULE__, host_id, envelope),
    do: GenServer.call(server, {:receive, host_id, envelope})

  def status(server \\ __MODULE__, host_id, session_id \\ nil),
    do: GenServer.call(server, {:status, host_id, session_id})

  def revoke(server \\ __MODULE__, host_id), do: GenServer.call(server, {:revoke, host_id})

  def authorize_artifact(server \\ __MODULE__, credential, upload_id, grant_ref),
    do:
      GenServer.call(
        server,
        {:authorize_artifact, credential_hash(credential), upload_id, grant_ref}
      )

  def store_artifact(server \\ __MODULE__, reservation_id, upload_id, media_type, bytes),
    do: GenServer.call(server, {:store_artifact, reservation_id, upload_id, media_type, bytes})

  def fetch_artifact(server \\ __MODULE__, credential, artifact_ref),
    do: GenServer.call(server, {:fetch_artifact, credential_hash(credential), artifact_ref})

  @impl true
  def init(opts) do
    hosts = persisted_hosts()

    {:ok,
     %{
       pairings: %{},
       hosts: hosts,
       requests: %{},
       proposals: %{},
       grants: %{},
       terminals: %{},
       terminal_seq: 0,
       rejections: 0,
       now: opts[:now] || (&System.system_time/1)
     }}
  end

  # Persistence is best-effort: a store failure (e.g. transient sqlite
  # contention) degrades to the pre-persistence behavior of an orphaned
  # credential rather than taking the broker down.
  defp persisted_hosts do
    case CredentialStore.list_hosts() do
      hosts when is_list(hosts) ->
        Map.new(hosts, fn host ->
          {host.host_id,
           disconnected_host(%{credential_hash: host.credential_hash, revoked?: host.revoked})}
        end)

      {:error, reason} ->
        Logger.warning(
          "browser broker could not load persisted host credentials: #{inspect(reason)}"
        )

        %{}
    end
  rescue
    error ->
      Logger.warning(
        "browser broker could not load persisted host credentials: #{inspect(error)}"
      )

      %{}
  end

  defp disconnected_host(persisted) do
    %{
      generation: nil,
      transport: nil,
      monitor: nil,
      capabilities: nil,
      outbound_sequence: 0,
      inbound_sequence: 0,
      last_message_id: nil,
      attachment: nil,
      pending_request_id: nil,
      credential_hash: persisted.credential_hash,
      revoked?: persisted.revoked?
    }
  end

  @impl true
  def handle_call({:issue_pairing, ttl}, _from, state) when ttl > 0 do
    code = token(18)
    expires = now_ms(state) + ttl
    pairing = %{hash: pairing_hash(code), expires: expires}

    {:reply, {:ok, %{pairing_code: code, expires_at_ms: expires}},
     put_in(state.pairings[pairing.hash], pairing)}
  end

  def handle_call({:connect, auth_digest, transport, hello}, _from, state) do
    with {:ok, host_id, issued, digest, state} <- authenticate(auth_digest, state),
         {:ok, state} <- finalize_existing(state, host_id, "reconnected") do
      generation = token(18)
      capabilities = hello["body"]["capabilities"]
      monitor = Process.monitor(transport)

      host = %{
        generation: generation,
        transport: transport,
        monitor: monitor,
        capabilities: capabilities,
        outbound_sequence: 1,
        inbound_sequence: 0,
        last_message_id: nil,
        attachment: nil,
        pending_request_id: nil,
        credential_hash: digest,
        revoked?: false
      }

      case emit("browser-host:#{host_id}", "browser.host.connected", %{
             "host_id" => host_id,
             "connection_generation" => generation,
             "capabilities" => capabilities
           }) do
        {:ok, _event} ->
          state = put_in(state.hosts[host_id], host)
          persist_credential(host_id, digest)

          {:reply,
           {:ok,
            %{
              host_id: host_id,
              credential: issued,
              generation: generation,
              capabilities: capabilities
            }}, state}

        {:error, _changeset} ->
          Process.demonitor(monitor, [:flush])
          {:reply, {:error, :unavailable}, state}
      end
    else
      error ->
        {:reply, connect_error(error), record_rejection(state)}
    end
  end

  def handle_call({:disconnect, host_id, generation}, _from, state) do
    case state.hosts[host_id] do
      %{generation: ^generation} ->
        case finalize_generation(state, host_id, generation, "disconnected") do
          {:ok, state} -> {:reply, :ok, state}
          {:error, state} -> {:reply, {:error, structured("unavailable")}, state}
        end

      _ ->
        {:reply, {:error, structured("stale")}, state}
    end
  end

  def handle_call({:status, host_id, session_id}, _from, state) do
    case state.hosts[host_id] do
      nil ->
        {:reply, {:error, structured("unavailable")}, state}

      host ->
        attachment =
          case host.attachment do
            %{session_id: ^session_id} = owned when is_binary(session_id) -> owned
            nil -> nil
            _other -> :owned_by_other_session
          end

        {:reply,
         {:ok,
          %{
            generation: host.generation,
            capabilities: host.capabilities,
            connected: is_pid(host.transport),
            attached: host.attachment != nil,
            attachment: attachment
          }}, state}
    end
  end

  def handle_call({:revoke, host_id}, _from, state) do
    case state.hosts[host_id] do
      # Hosts that could not be loaded at boot are unknown here but still saved.
      nil ->
        case persist_revocation(host_id) do
          :ok -> {:reply, :ok, state}
          :error -> {:reply, {:error, structured("unavailable")}, state}
        end

      host ->
        if is_pid(host.transport), do: send(host.transport, {:browser_fenced, host.generation})

        # Fence in memory and on disk before anything that can fail. The caller
        # hears :ok only when the revocation will also survive a restart.
        state = put_in(state.hosts[host_id].revoked?, true)
        saved = persist_revocation(host_id)

        case {finalize_revoked(state, host_id, host), saved} do
          {{:ok, state}, :ok} -> {:reply, :ok, state}
          {{_closed, state}, _saved} -> {:reply, {:error, structured("unavailable")}, state}
        end
    end
  end

  def handle_call({:authorize_artifact, digest, upload_id, grant_ref}, _from, state) do
    with {:ok, host_id, host} <- host_for_credential(state, digest),
         %{
           host_id: ^host_id,
           generation: generation,
           grant: grant,
           reservation_id: nil
         } <- state.grants[upload_id] || {:error, "stale"},
         true <- generation == host.generation || {:error, "stale"},
         true <- grant["grant_ref"] == grant_ref || {:error, "stale"},
         :active <- Protocol.deadline_status(grant["deadline_ms"], now_ms(state)) do
      reservation_id = token(18)
      state = put_in(state.grants[upload_id].reservation_id, reservation_id)
      {:reply, {:ok, %{reservation_id: reservation_id, max_bytes: grant["max_bytes"]}}, state}
    else
      {:error, code} -> {:reply, {:error, structured(code)}, state}
      _ -> {:reply, {:error, structured("stale")}, state}
    end
  end

  def handle_call({:fetch_artifact, digest, artifact_ref}, _from, state) do
    with {:ok, host_id, _host} <- host_for_credential(state, digest),
         %{host_id: ^host_id} = artifact <-
           rescue_database(fn -> Artifacts.get(artifact_ref) end) do
      {:reply, {:ok, artifact}, state}
    else
      _ -> {:reply, {:error, structured("unavailable")}, state}
    end
  end

  def handle_call({:store_artifact, reservation_id, upload_id, claimed_type, bytes}, _from, state) do
    with %{
           host_id: host_id,
           generation: generation,
           session_id: session_id,
           request_id: request_id,
           grant: grant,
           reservation_id: ^reservation_id
         } <-
           state.grants[upload_id] || {:error, "stale"},
         :active <- Protocol.deadline_status(grant["deadline_ms"], now_ms(state)),
         true <- byte_size(bytes) <= grant["max_bytes"] || {:error, "artifact_too_large"},
         {:ok, media_type, width, height} <- ImageEvidence.inspect(bytes),
         true <- media_type == claimed_type || {:error, "malformed_message"},
         true <- media_type in grant["media_types"] || {:error, "restricted"} do
      receipt = artifact_receipt(upload_id, media_type, bytes, width, height)
      pending = state.requests[{generation, request_id}]

      payload = %{
        "host_id" => host_id,
        "connection_generation" => generation,
        "request_id" => request_id,
        "artifact_receipt" => receipt
      }

      opts = [
        provenance: Events.provenance(:harness, "browser-broker"),
        causation_id: pending.started_event_id,
        correlation_id: request_id
      ]

      attrs = %{
        artifact_ref: receipt["artifact_ref"],
        host_id: host_id,
        connection_generation: generation,
        session_id: session_id,
        request_id: request_id,
        causation_id: pending.started_event_id,
        media_type: media_type,
        byte_size: byte_size(bytes),
        sha256: receipt["sha256"],
        width: width,
        height: height,
        bytes: bytes
      }

      event = {session_id, "browser.artifact.stored", payload, opts}

      case rescue_database(fn -> Artifacts.store_with_event(attrs, event) end) do
        {:ok, _artifact, _event} ->
          state = %{state | grants: Map.delete(state.grants, upload_id)}
          state = put_in(state.requests[{generation, request_id}].artifact_receipt, receipt)
          {:reply, {:ok, receipt}, state}

        {:error, _reason} ->
          {:reply, {:error, structured("unavailable")}, state}
      end
    else
      {:error, code} ->
        {:reply, {:error, structured(code)},
         %{state | grants: Map.delete(state.grants, upload_id)}}

      _ ->
        {:reply, {:error, structured("malformed_message")},
         %{state | grants: Map.delete(state.grants, upload_id)}}
    end
  end

  def handle_call({:request, session_id, host_id, operation, params, opts}, from, state) do
    deadline = Keyword.get(opts, :deadline_ms, now_ms(state) + 5_000)
    request_id = Keyword.get_lazy(opts, :request_id, fn -> token(18) end)
    request_hash = request_identity_hash(operation, params, deadline)

    case terminal_status(state, host_id, request_id, request_hash) do
      {:replay, outcome} ->
        {:reply, outcome, state}

      :conflict ->
        {:reply, {:error, structured("duplicate_conflict")}, state}

      :new ->
        with %{transport: transport, revoked?: false} = host when is_pid(transport) <-
               state.hosts[host_id] || {:error, "disconnected"},
             :ok <- request_unique(state, host.generation, request_id),
             :ok <- terminal_capacity(state, host.generation),
             :ok <- dispatch_deadline(deadline, state),
             :ok <-
               Operations.validate_request(
                 operation,
                 params,
                 deadline,
                 request_id
               ),
             {:ok, permission_payload} <-
               authorize_permission(state, host_id, session_id, operation, params, request_id),
             {:ok, state} <-
               reserve_operation(state, host_id, session_id, operation, params, request_id) do
          body = %{
            "request_id" => request_id,
            "operation" => operation,
            "deadline_ms" => deadline,
            "params" => params
          }

          envelope = envelope("request", host.generation, host.outbound_sequence + 1, body)
          {:ok, envelope} = Protocol.validate(envelope)

          case emit_dispatch_events(session_id, permission_payload, envelope, %{
                 "host_id" => host_id,
                 "connection_generation" => host.generation,
                 "request_id" => request_id,
                 "operation" => operation,
                 "deadline_ms" => deadline
               }) do
            {:ok, started_event_id} ->
              timer =
                Process.send_after(
                  self(),
                  {:deadline, host_id, host.generation, request_id},
                  max(deadline - now_ms(state), 0)
                )

              pending = %{
                from: from,
                session_id: session_id,
                host_id: host_id,
                generation: host.generation,
                operation: operation,
                request_id: request_id,
                params: params,
                artifact_receipt: nil,
                started_event_id: started_event_id,
                hash: request_hash,
                timer: timer
              }

              state =
                state
                |> put_in([:hosts, host_id, :outbound_sequence], host.outbound_sequence + 1)
                |> put_in([:requests, {host.generation, request_id}], pending)
                |> maybe_register_grant(
                  host_id,
                  host.generation,
                  session_id,
                  request_id,
                  operation,
                  params
                )

              send(transport, {:browser_request, envelope})
              {:noreply, state}

            {:error, _} ->
              {:reply, {:error, structured("unavailable")},
               release_reserved(state, host_id, operation)}
          end
        else
          {:error, code} when is_binary(code) ->
            {:reply, {:error, structured(code)}, state}

          {:error, %{code: :malformed_message, message: message}} ->
            {:reply, {:error, structured(param_error_code(operation, params), message)}, state}

          {:error, {_kind, _message}} ->
            {:reply, {:error, structured("malformed_message")}, state}

          _ ->
            {:reply, {:error, structured("disconnected")}, state}
        end
    end
  end

  def handle_call({:receive, host_id, raw}, _from, state) do
    with %{generation: generation} = host when is_binary(generation) <-
           state.hosts[host_id] || {:error, "unavailable"},
         {:ok, envelope} <- Protocol.validate(raw),
         :current <- Protocol.generation_status(generation, envelope["connection_generation"]),
         status <-
           Protocol.sequence_status(
             host.inbound_sequence,
             host.last_message_id,
             envelope["sequence"],
             envelope["message_id"]
           ),
         :ok <- accept_sequence(status),
         {:ok, state, reply} <- accept_response(state, host_id, envelope, status) do
      {:reply, reply, state}
    else
      {:replay, reply} ->
        {:reply, reply, state}

      # A restarted broker knows the host but no longer this connection.
      %{generation: nil} ->
        {:reply, {:error, structured("disconnected")}, state}

      # Events could not be saved: nothing changed, so the host may send it again.
      {:error, "unavailable"} ->
        {:reply, {:error, structured("unavailable")}, state}

      {:error, code} when is_binary(code) ->
        {:reply, {:error, structured(code)}, consume_sequence(state, host_id, raw)}

      _ ->
        {:reply, {:error, structured("malformed_message")}, consume_sequence(state, host_id, raw)}
    end
  end

  @impl true
  def handle_info({:deadline, host_id, generation, request_id}, state) do
    key = {generation, request_id}

    case Map.pop(state.requests, key) do
      {nil, _} ->
        {:noreply, state}

      {pending, requests} ->
        error = structured("timed_out")

        case emit(
               pending.session_id,
               "browser.request.failed",
               event_payload(pending, %{"error" => error}),
               causation_id: pending.started_event_id,
               correlation_id: pending.request_id
             ) do
          {:ok, _event} ->
            if host = state.hosts[host_id] do
              if is_pid(host.transport), do: send(host.transport, {:browser_cancel, request_id})
            end

            GenServer.reply(pending.from, {:error, error})

            state =
              state
              |> Map.put(:requests, requests)
              |> release_operation(pending)
              |> put_terminal(pending, {:error, error})

            {:noreply, state}

          {:error, _changeset} ->
            Process.send_after(
              self(),
              {:deadline, host_id, generation, request_id},
              @deadline_retry_ms
            )

            {:noreply, state}
        end
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason} = down, state) do
    case Enum.find(state.hosts, fn {_id, host} -> host.monitor == monitor end) do
      {host_id, host} ->
        case finalize_generation(state, host_id, host.generation, "transport_died") do
          {:ok, state} ->
            {:noreply, state}

          # Nothing else would close this connection. Once it is closed or
          # replaced, the monitor no longer matches and a late retry does nothing.
          {:error, state} ->
            Process.send_after(self(), down, @down_retry_ms)
            {:noreply, state}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(:rejection_window_ended, state) do
    dropped = state.rejections - @max_rejection_events

    if dropped > 0 do
      Logger.warning(
        "#{dropped} more refused browser connections in the last minute were not recorded"
      )
    end

    {:noreply, %{state | rejections: 0}}
  end

  # The host counts every envelope it sends, including those refused here (a late
  # response, say). Counting them too keeps the next envelope from looking like a
  # gap. Only the immediate next sequence of the current generation moves the count.
  defp consume_sequence(state, host_id, %{
         "connection_generation" => generation,
         "sequence" => sequence,
         "message_id" => message_id
       })
       when is_binary(generation) do
    with %{generation: ^generation} = host <- state.hosts[host_id],
         :next <-
           Protocol.sequence_status(
             host.inbound_sequence,
             host.last_message_id,
             sequence,
             message_id
           ) do
      host = %{host | inbound_sequence: sequence, last_message_id: message_id}
      %{state | hosts: Map.put(state.hosts, host_id, host)}
    else
      _ -> state
    end
  end

  defp consume_sequence(state, _host_id, _raw), do: state

  defp accept_response(state, host_id, %{"kind" => "response", "body" => body} = envelope, status) do
    key = {envelope["connection_generation"], body["request_id"]}

    case state.requests[key] do
      nil ->
        if status == :replay, do: {:replay, :ok}, else: {:error, "stale"}

      pending ->
        if body["operation"] != pending.operation or not target_current?(state, pending) do
          {:error, "duplicate_conflict"}
        else
          {outcome, type, state} = response_outcome(state, host_id, pending, body)

          with :ok <- emit_response_events(pending, type, body, outcome, envelope) do
            Process.cancel_timer(pending.timer, async: true, info: false)
            state = state |> release_operation(pending) |> put_terminal(pending, outcome)
            GenServer.reply(pending.from, outcome)
            host = state.hosts[host_id]

            host = %{
              host
              | inbound_sequence: envelope["sequence"],
                last_message_id: envelope["message_id"]
            }

            {:ok,
             %{
               state
               | hosts: Map.put(state.hosts, host_id, host),
                 requests: Map.delete(state.requests, key)
             }, :ok}
          else
            _ -> {:error, "unavailable"}
          end
        end
    end
  end

  defp accept_response(
         _state,
         _host_id,
         %{"kind" => "host_event"},
         :replay
       ),
       do: {:replay, :ok}

  defp accept_response(
         state,
         host_id,
         %{"kind" => "host_event", "body" => %{"data" => data}} = envelope,
         _status
       ) do
    case data do
      %{"event" => "attach_proposed", "attach_proposal_id" => proposal_id}
      when is_binary(proposal_id) and byte_size(proposal_id) in 1..128 ->
        host = state.hosts[host_id]

        proposal = %{
          id: proposal_id,
          generation: host.generation,
          expires_at_ms: now_ms(state) + 30_000,
          reserved_by: nil,
          evidence: WireEvidence.sanitize(Map.take(data, ["url", "title"])).value
        }

        replaced = state.proposals[host_id]

        if replaced && replaced.reserved_by do
          {:error, "duplicate_conflict"}
        else
          case emit("browser-host:#{host_id}", "browser.attachment.changed", %{
                 "state" => "proposed",
                 "host_id" => host_id,
                 "connection_generation" => host.generation,
                 "attach_proposal_id" => proposal_id,
                 "replaced_proposal_id" => replaced && replaced.id,
                 "target" => proposal.evidence
               }) do
            {:ok, _event} ->
              host = %{
                host
                | inbound_sequence: envelope["sequence"],
                  last_message_id: envelope["message_id"]
              }

              {:ok,
               %{
                 state
                 | hosts: Map.put(state.hosts, host_id, host),
                   proposals: Map.put(state.proposals, host_id, proposal)
               }, :ok}

            {:error, _changeset} ->
              {:error, "unavailable"}
          end
        end

      %{"event" => event}
      when event in ~w(detached tab_closed target_replaced permission_revoked restricted) ->
        host = state.hosts[host_id]

        if invalidation_matches?(host.attachment, data) do
          session_id =
            if host.attachment, do: host.attachment.session_id, else: "browser-host:#{host_id}"

          # With nothing attached, repeated events have equal payloads, so an ID
          # derived from the payload would collide.
          lifecycle =
            {session_id, "browser.attachment.changed",
             %{
               "state" => event,
               "host_id" => host_id,
               "connection_generation" => host.generation,
               "attachment_id" => host.attachment && host.attachment.attachment_id,
               "document_id" => host.attachment && host.attachment.document_id
             }, [event_id: Ecto.UUID.generate()]}

          case invalidate_target(state, host_id, invalidation_code(event), lifecycle) do
            {:ok, state} ->
              host = state.hosts[host_id]

              host = %{
                host
                | attachment: nil,
                  pending_request_id: nil,
                  inbound_sequence: envelope["sequence"],
                  last_message_id: envelope["message_id"]
              }

              {:ok,
               %{
                 state
                 | hosts: Map.put(state.hosts, host_id, host),
                   proposals: Map.delete(state.proposals, host_id)
               }, :ok}

            {:error, _state} ->
              {:error, "unavailable"}
          end
        else
          {:error, "stale"}
        end

      _ ->
        {:error, "malformed_message"}
    end
  end

  defp accept_response(_state, _host_id, _envelope, _status), do: {:error, "malformed_message"}

  defp response_outcome(state, host_id, _pending, %{"error" => error}),
    do: {{:error, error}, "browser.request.failed", maybe_clear_attachment(state, host_id, error)}

  defp response_outcome(state, host_id, pending, %{"result" => result}) do
    with :ok <- Operations.validate_exchange(pending.operation, pending.params, result),
         :ok <- verify_server_artifact(pending, result) do
      {{:ok, result}, "browser.request.completed",
       update_attachment(state, host_id, pending, result)}
    else
      _ ->
        {{:error, structured("malformed_message")}, "browser.request.failed", state}
    end
  end

  defp verify_server_artifact(
         %{operation: "browser_screenshot", artifact_receipt: receipt},
         result
       )
       when is_map(receipt) do
    if result["artifact_receipt"] == receipt, do: :ok, else: {:error, "stale"}
  end

  defp verify_server_artifact(%{operation: "browser_screenshot"}, _result),
    do: {:error, "stale"}

  defp verify_server_artifact(_pending, _result), do: :ok

  defp update_attachment(state, host_id, %{operation: "browser_attach", session_id: sid}, result),
    do:
      put_in(state.hosts[host_id].attachment, %{
        session_id: sid,
        attachment_id: result["attachment_id"],
        document_id: result["document_id"]
      })

  defp update_attachment(state, host_id, %{operation: "browser_detach"}, _result),
    do: put_in(state.hosts[host_id].attachment, nil)

  defp update_attachment(state, host_id, %{operation: "browser_navigate"}, result),
    do: put_in(state.hosts[host_id].attachment.document_id, result["document_id"])

  defp update_attachment(state, _host_id, _pending, _result), do: state

  defp maybe_clear_attachment(state, host_id, %{"code" => code})
       when code in ~w(not_attached tab_closed target_replaced permission_revoked restricted),
       do: put_in(state.hosts[host_id].attachment, nil)

  defp maybe_clear_attachment(state, _host_id, _error), do: state

  # The operator detached in the extension: a state, not one of the error codes.
  defp invalidation_code("detached"), do: "not_attached"
  defp invalidation_code(event), do: event

  defp invalidation_matches?(nil, _data), do: true

  defp invalidation_matches?(attachment, data) do
    optional_match?(data["attachment_id"], attachment.attachment_id) and
      optional_match?(data["document_id"], attachment.document_id)
  end

  defp optional_match?(nil, _current), do: true
  defp optional_match?(incoming, current), do: incoming == current

  defp lease_check(%{attachment: nil}, _sid, "browser_attach", _params), do: :ok

  defp lease_check(%{attachment: %{session_id: sid}}, sid, "browser_attach", _params),
    do: {:error, "duplicate_conflict"}

  defp lease_check(%{attachment: %{session_id: sid}}, sid, _op, _params), do: :ok
  defp lease_check(_host, _sid, "browser_status", _params), do: :ok
  defp lease_check(%{attachment: nil}, _sid, _op, _params), do: {:error, "not_attached"}
  defp lease_check(_host, _sid, _op, _params), do: {:error, "unavailable"}

  defp authorize_permission(state, host_id, session_id, operation, params, request_id) do
    host = state.hosts[host_id]
    proposal = proposal_state(state, host_id, params)

    context = %{
      session_authorized?: is_binary(session_id) and session_id != "",
      lease_valid?: lease_check(host, session_id, operation, params) == :ok,
      proposal_valid?: proposal == :active,
      proposal_expired?: proposal == :expired
    }

    decision = PermissionPolicy.decide(operation, params, context)

    payload =
      %{
        "schema_version" => 1,
        "host_id" => host_id,
        "connection_generation" => host.generation,
        "request_id" => request_id,
        "operation" => operation,
        "decision" => if(decision.allowed?, do: "allowed", else: "denied"),
        "reason" => decision.reason
      }
      |> maybe_put_decision("destination", decision[:destination])
      |> maybe_put_decision("origin", decision[:origin])

    if decision.allowed? do
      {:ok, payload}
    else
      case emit(session_id, "permission.check", payload, correlation_id: request_id) do
        {:ok, _event} -> {:error, denial_code(decision.reason)}
        {:error, _changeset} -> {:error, "unavailable"}
      end
    end
  end

  defp denial_code("attach_proposal_expired"), do: "proposal_expired"
  defp denial_code(_reason), do: "restricted"

  defp proposal_state(state, host_id, params) do
    case state.proposals[host_id] do
      %{id: id, generation: generation, expires_at_ms: expiry, reserved_by: nil} ->
        cond do
          id != params["attach_proposal_id"] -> :missing
          generation != state.hosts[host_id].generation -> :missing
          expiry > now_ms(state) -> :active
          true -> :expired
        end

      _ ->
        :missing
    end
  end

  defp maybe_put_decision(map, _key, nil), do: map
  defp maybe_put_decision(map, key, value), do: Map.put(map, key, value)

  defp reserve_operation(state, _host_id, _session_id, "browser_status", _params, _request_id),
    do: {:ok, state}

  defp reserve_operation(state, host_id, session_id, operation, params, request_id) do
    host = state.hosts[host_id]

    with true <- is_nil(host.pending_request_id) || {:error, "unavailable"},
         :ok <- reserve_proposal(state, host_id, session_id, operation, params, request_id) do
      state = put_in(state.hosts[host_id].pending_request_id, request_id)

      state =
        if operation == "browser_attach" do
          put_in(state.proposals[host_id].reserved_by, %{
            session_id: session_id,
            request_id: request_id
          })
        else
          state
        end

      {:ok, state}
    end
  end

  defp reserve_proposal(state, host_id, session_id, "browser_attach", params, _request_id) do
    case state.proposals[host_id] do
      %{id: id, generation: generation, expires_at_ms: expiry, reserved_by: nil} ->
        if id == params["attach_proposal_id"] and
             generation == state.hosts[host_id].generation and expiry > now_ms(state) and
             is_binary(session_id),
           do: :ok,
           else: {:error, "stale"}

      _ ->
        {:error, "stale"}
    end
  end

  defp reserve_proposal(_state, _host_id, _session_id, _operation, _params, _request_id),
    do: :ok

  defp release_operation(state, pending) do
    state =
      case state.hosts[pending.host_id] do
        %{generation: generation, pending_request_id: request_id}
        when generation == pending.generation and request_id == pending.request_id ->
          put_in(state.hosts[pending.host_id].pending_request_id, nil)

        _ ->
          state
      end

    state =
      if pending.operation == "browser_attach" do
        %{state | proposals: Map.delete(state.proposals, pending.host_id)}
      else
        state
      end

    if pending.operation == "browser_screenshot" do
      upload_id = pending.params["artifact_upload"]["upload_id"]
      %{state | grants: Map.delete(state.grants, upload_id)}
    else
      state
    end
  end

  defp release_reserved(state, host_id, operation) do
    state = put_in(state.hosts[host_id].pending_request_id, nil)

    if operation == "browser_attach",
      do: %{state | proposals: Map.delete(state.proposals, host_id)},
      else: state
  end

  defp target_current?(_state, %{operation: "browser_status"}), do: true

  defp target_current?(state, %{
         operation: "browser_attach",
         host_id: host_id,
         generation: generation,
         request_id: request_id
       }) do
    match?(
      %{generation: ^generation, pending_request_id: ^request_id, attachment: nil},
      state.hosts[host_id]
    )
  end

  defp target_current?(state, pending) do
    case state.hosts[pending.host_id] do
      %{generation: generation, pending_request_id: request_id, attachment: attachment}
      when generation == pending.generation and request_id == pending.request_id ->
        attachment != nil and attachment.session_id == pending.session_id and
          attachment.attachment_id == pending.params["attachment_id"] and
          document_current?(pending.operation, attachment, pending.params)

      _ ->
        false
    end
  end

  defp document_current?(operation, attachment, params)
       when operation in ~w(browser_navigate browser_snapshot browser_screenshot),
       do: attachment.document_id == params["document_id"]

  defp document_current?(_operation, _attachment, _params), do: true

  defp request_unique(state, generation, request_id) do
    if Map.has_key?(state.requests, {generation, request_id}),
      do: {:error, "duplicate_conflict"},
      else: :ok
  end

  defp terminal_capacity(state, generation) do
    count =
      Enum.count(state.terminals, fn {{stored_generation, _id}, _} ->
        stored_generation == generation
      end)

    if count < 256, do: :ok, else: {:error, "unavailable"}
  end

  defp request_identity_hash(operation, params, deadline),
    do:
      Protocol.canonical_hash(%{
        "operation" => operation,
        "params" => params,
        "deadline_ms" => deadline
      })
      |> elem(1)

  defp terminal_status(state, host_id, request_id, hash) do
    with %{generation: generation} <- state.hosts[host_id],
         %{hash: stored_hash, outcome: outcome} <- state.terminals[{generation, request_id}] do
      if stored_hash == hash, do: {:replay, outcome}, else: :conflict
    else
      _ -> :new
    end
  end

  defp put_terminal(state, pending, outcome) do
    key = {pending.generation, pending.request_id}
    terminal_seq = state.terminal_seq + 1

    terminals =
      Map.put(state.terminals, key, %{hash: pending.hash, outcome: outcome, seq: terminal_seq})

    %{state | terminals: terminals, terminal_seq: terminal_seq}
  end

  defp record_rejection(state) do
    if state.rejections == 0 do
      Process.send_after(self(), :rejection_window_ended, @rejection_window_ms)
    end

    if state.rejections < @max_rejection_events do
      _ =
        emit("browser-host:rejected", "browser.host.rejected", %{
          "reason" => "authentication_or_protocol"
        })
    end

    %{state | rejections: state.rejections + 1}
  end

  defp auth_digest(%{"pairing_code" => code}) when is_binary(code),
    do: {:pairing, pairing_hash(code)}

  defp auth_digest(%{"host_id" => id, "credential" => credential}) when is_binary(credential),
    do: {:host, id, credential_hash(credential)}

  defp auth_digest(_auth), do: :none

  defp authenticate({:pairing, digest}, state) do
    case Map.pop(state.pairings, digest) do
      {%{expires: expiry}, pairings} ->
        if expiry > now_ms(state) do
          credential = token(@credential_bytes)
          state = %{state | pairings: pairings}
          {:ok, token(12), credential, credential_hash(credential), state}
        else
          {:error, :unauthorized}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp authenticate({:host, id, digest}, state) do
    case state.hosts[id] do
      %{credential_hash: stored, revoked?: false} ->
        if Plug.Crypto.secure_compare(stored, digest),
          do: {:ok, id, nil, digest, state},
          else: {:error, :unauthorized}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp authenticate(:none, _state), do: {:error, :unauthorized}

  defp host_for_credential(state, digest) do
    Enum.find_value(state.hosts, {:error, "unavailable"}, fn {id, host} ->
      if not host.revoked? and Plug.Crypto.secure_compare(host.credential_hash, digest),
        do: {:ok, id, host}
    end)
  end

  defp artifact_receipt(upload_id, media_type, bytes, width, height),
    do: %{
      "receipt_id" => token(12),
      "artifact_ref" => "browser-artifact-" <> token(12),
      "upload_id" => upload_id,
      "media_type" => media_type,
      "byte_size" => byte_size(bytes),
      "sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
      "width" => width,
      "height" => height
    }

  defp maybe_register_grant(
         state,
         host_id,
         generation,
         session_id,
         request_id,
         "browser_screenshot",
         params
       ) do
    grant = params["artifact_upload"]

    entry = %{
      host_id: host_id,
      generation: generation,
      session_id: session_id,
      request_id: request_id,
      grant: grant,
      reservation_id: nil
    }

    put_in(state.grants[grant["upload_id"]], entry)
  end

  defp maybe_register_grant(
         state,
         _host_id,
         _generation,
         _session_id,
         _request_id,
         _operation,
         _params
       ),
       do: state

  defp accept_sequence(:next), do: :ok
  defp accept_sequence(:replay), do: :ok
  defp accept_sequence(error), do: error

  defp finalize_existing(state, host_id, reason) do
    case state.hosts[host_id] do
      nil ->
        {:ok, state}

      %{transport: nil, pending_request_id: nil, attachment: nil} ->
        {:ok, state}

      host ->
        if is_pid(host.transport), do: send(host.transport, {:browser_fenced, host.generation})
        finalize_generation(state, host_id, host.generation, reason)
    end
  end

  # Revoking again after a failed save: the generation already ended, and its
  # disconnect event has a deterministic ID that cannot be inserted twice.
  defp finalize_revoked(state, _host_id, %{revoked?: true, transport: nil}), do: {:ok, state}

  defp finalize_revoked(state, host_id, host),
    do: finalize_generation(state, host_id, host.generation, "revoked")

  defp invalidate_target(state, host_id, code, lifecycle) do
    host = state.hosts[host_id]

    pending =
      Enum.filter(state.requests, fn {_key, request} ->
        request.host_id == host_id and request.generation == host.generation
      end)

    events =
      [lifecycle] ++
        Enum.map(pending, fn {_key, request} ->
          error = structured(code)

          {request.session_id, "browser.request.failed",
           event_payload(request, %{"error" => error}),
           [causation_id: request.started_event_id, correlation_id: request.request_id]}
        end)

    case emit_all(events) do
      :ok ->
        requests =
          Enum.reduce(pending, state.requests, fn {key, request}, requests ->
            Process.cancel_timer(request.timer, async: true, info: false)
            GenServer.reply(request.from, {:error, structured(code)})
            Map.delete(requests, key)
          end)

        grants =
          Map.reject(state.grants, fn {_id, grant} ->
            grant.host_id == host_id and grant.generation == host.generation
          end)

        state =
          Enum.reduce(pending, %{state | requests: requests}, fn {_key, request}, state ->
            put_terminal(state, request, {:error, structured(code)})
          end)

        {:ok, %{state | grants: grants}}

      {:error, _changeset} ->
        {:error, state}
    end
  end

  defp finalize_generation(state, host_id, generation, reason) do
    {_remaining, pending} = take_generation(state.requests, host_id, generation)

    events =
      [
        {"browser-host:#{host_id}", "browser.host.disconnected",
         %{"host_id" => host_id, "connection_generation" => generation, "reason" => reason}, []}
      ] ++
        Enum.map(pending, fn {_key, request} ->
          {request.session_id, "browser.request.failed",
           event_payload(request, %{"error" => structured("outcome_unknown")}),
           [causation_id: request.started_event_id, correlation_id: request.request_id]}
        end)

    case emit_all(events) do
      :ok ->
        Enum.each(pending, fn {_key, request} ->
          Process.cancel_timer(request.timer, async: true, info: false)
          GenServer.reply(request.from, {:error, structured("outcome_unknown")})
        end)

        if host = state.hosts[host_id] do
          if is_reference(host.monitor), do: Process.demonitor(host.monitor, [:flush])
        end

        {requests, _} = take_generation(state.requests, host_id, generation)

        state =
          Enum.reduce(pending, %{state | requests: requests}, fn {_key, request}, state ->
            put_terminal(state, request, {:error, structured("outcome_unknown")})
          end)

        grants =
          Map.reject(state.grants, fn {_upload_id, grant} ->
            grant.host_id == host_id and grant.generation == generation
          end)

        host = state.hosts[host_id]
        host = %{host | transport: nil, monitor: nil, attachment: nil, pending_request_id: nil}

        terminals =
          Map.reject(state.terminals, fn {{stored_generation, _id}, _} ->
            stored_generation == generation
          end)

        {:ok,
         %{
           state
           | hosts: Map.put(state.hosts, host_id, host),
             proposals: Map.delete(state.proposals, host_id),
             grants: grants,
             terminals: terminals
         }}

      {:error, _changeset} ->
        {:error, state}
    end
  end

  defp emit_all(events) do
    events =
      Enum.map(events, fn {sid, type, payload, opts} ->
        opts =
          opts
          |> Keyword.put(:provenance, Events.provenance(:harness, "browser-broker"))
          |> Keyword.put_new_lazy(:event_id, fn ->
            deterministic_event_id(sid, type, payload, opts)
          end)

        {sid, type, payload, opts}
      end)

    case Application.get_env(:stateagent, :browser_event_emitter) do
      nil ->
        with {:ok, _events} <- rescue_database(fn -> Events.emit_batch(events) end), do: :ok

      _custom ->
        Enum.reduce_while(events, :ok, fn {sid, type, payload, opts}, :ok ->
          case emit(sid, type, payload, opts) do
            {:ok, _event} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
    end
  end

  defp deterministic_event_id(sid, type, payload, opts) do
    material = {sid, type, payload, opts[:causation_id], opts[:correlation_id]}

    "browser-event-" <>
      Base.url_encode64(:crypto.hash(:sha256, :erlang.term_to_binary(material)), padding: false)
  end

  defp take_generation(requests, host, generation),
    do:
      Enum.reduce(requests, {%{}, []}, fn {key, req}, {keep, take} ->
        if req.host_id == host and req.generation == generation,
          do: {keep, [{key, req} | take]},
          else: {Map.put(keep, key, req), take}
      end)

  defp envelope(kind, generation, sequence, body),
    do: %{
      "protocol_version" => 1,
      "kind" => kind,
      "message_id" => token(12),
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => generation,
      "sequence" => sequence,
      "body" => body
    }

  defp emit(sid, type, payload, opts \\ []) do
    emitter = Application.get_env(:stateagent, :browser_event_emitter, &Events.emit/4)

    opts = Keyword.put(opts, :provenance, Events.provenance(:harness, "browser-broker"))
    rescue_database(fn -> emitter.(sid, type, payload, opts) end)
  end

  # A locked database raises instead of returning an error. Without the rescue it
  # would take the broker and every connection down. The error's message can hold
  # stored contents, so only its type is logged.
  defp rescue_database(work) do
    work.()
  rescue
    error ->
      Logger.error("browser broker database error: #{inspect(error.__struct__)}")
      {:error, :unavailable}
  end

  defp response_event(%{"result" => result}),
    do: %{"result" => WireEvidence.sanitize(result).value}

  defp response_event(%{"error" => error}), do: %{"error" => error}

  defp wire_evidence(envelope) do
    envelope
    |> WireEvidence.sanitize()
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp emit_dispatch_events(session_id, permission_payload, envelope, started_payload) do
    permission_id = Ecto.UUID.generate()
    started_id = Ecto.UUID.generate()
    request_id = started_payload["request_id"]

    events = [
      {session_id, "permission.check", permission_payload,
       [event_id: permission_id, correlation_id: request_id]},
      {session_id, "browser.request.started", started_payload,
       [event_id: started_id, causation_id: permission_id, correlation_id: request_id]},
      {session_id, "browser.wire",
       Map.merge(%{"direction" => "outbound"}, wire_evidence(envelope)),
       [causation_id: started_id, correlation_id: request_id]}
    ]

    case emit_all(events) do
      :ok -> {:ok, started_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp emit_response_events(pending, type, body, outcome, envelope) do
    response_payload =
      case outcome do
        {:error, error} -> %{"error" => error}
        {:ok, _result} -> response_event(body)
      end

    base =
      {pending.session_id, type, event_payload(pending, response_payload),
       [causation_id: pending.started_event_id, correlation_id: pending.request_id]}

    wire =
      {pending.session_id, "browser.wire",
       Map.merge(%{"direction" => "inbound"}, wire_evidence(envelope)),
       [causation_id: pending.started_event_id, correlation_id: pending.request_id]}

    events =
      case {pending.operation, outcome} do
        {"browser_attach", {:ok, result}} ->
          [wire, base, attachment_event(pending, "attached", result)]

        {"browser_detach", {:ok, result}} ->
          [wire, base, attachment_event(pending, "detached", result)]

        {_operation, {:error, %{"code" => code}}}
        when code in ~w(not_attached tab_closed target_replaced permission_revoked restricted) ->
          [wire, base, attachment_event(pending, code, %{})]

        _ ->
          [wire, base]
      end

    emit_all(events)
  end

  defp attachment_event(pending, state, result),
    do:
      {pending.session_id, "browser.attachment.changed",
       %{
         "state" => state,
         "host_id" => pending.host_id,
         "connection_generation" => pending.generation,
         "request_id" => pending.request_id,
         "attachment_id" => result["attachment_id"],
         "document_id" => result["document_id"]
       }, [causation_id: pending.started_event_id, correlation_id: pending.request_id]}

  defp event_payload(pending, extra),
    do:
      Map.merge(
        %{
          "host_id" => pending.host_id,
          "connection_generation" => pending.generation,
          "request_id" => pending.request_id,
          "operation" => pending.operation
        },
        extra
      )

  defp persist_credential(host_id, credential_hash) do
    case CredentialStore.put_host(host_id, credential_hash) do
      {:ok, _record} ->
        :ok

      {:error, reason} ->
        Logger.warning("browser broker could not persist host credential: #{inspect(reason)}")
    end
  rescue
    error ->
      Logger.warning("browser broker could not persist host credential: #{inspect(error)}")
  end

  defp persist_revocation(host_id) do
    CredentialStore.mark_revoked(host_id)
  rescue
    error ->
      Logger.error("browser broker could not persist host revocation: #{inspect(error)}")
      :error
  end

  defp structured(code), do: Protocol.structured_error(code, code)

  defp structured(code, message) when is_binary(message),
    do: Protocol.structured_error(code, code, %{"detail" => message})

  defp param_error_code("browser_screenshot", params),
    do: if(is_map(params["artifact_upload"]), do: "malformed_params", else: "missing_grant")

  defp param_error_code(_operation, _params), do: "malformed_params"

  defp dispatch_deadline(deadline, state) when is_integer(deadline) do
    if deadline > now_ms(state), do: :ok, else: {:error, "invalid_deadline"}
  end

  defp dispatch_deadline(_deadline, _state), do: {:error, "invalid_deadline"}

  # A broker state here means the previous generation could not be closed.
  defp connect_error({:error, %{hosts: _}}), do: {:error, :unavailable}
  defp connect_error({:error, _reason}), do: {:error, :unauthorized}

  defp token(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  # Versions before v2 stored a plain SHA-256 and sent the credential in URLs,
  # where logs may still hold it. The prefix keeps those rows from ever matching.
  defp credential_hash(credential), do: hash("browser-host-credential:v2:" <> credential)
  defp pairing_hash(code), do: hash("browser-pairing-code:" <> code)
  defp hash(value), do: :crypto.hash(:sha256, value)

  defp now_ms(state), do: state.now.(:millisecond)

  defp call_timeout(opts) do
    Keyword.get_lazy(opts, :call_timeout, fn ->
      case opts[:deadline_ms] do
        deadline when is_integer(deadline) ->
          max(deadline - System.system_time(:millisecond) + 1_000, 1_000)

        _ ->
          6_000
      end
    end)
  end
end
