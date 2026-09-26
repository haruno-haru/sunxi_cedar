defmodule SunxiCedar.Worker do
  @moduledoc """
  Supervised `GenServer` owning an isolated `sunxi_cedar_worker` OS process.

  All calls into proprietary Allwinner CedarX shared libraries execute inside
  the external worker process so driver faults or hangs cannot crash the BEAM VM.
  DMA-BUF file descriptors for encoder input are transmitted over a private
  `AF_UNIX` `SCM_RIGHTS` channel (`SOCK_SEQPACKET` on Linux) authenticated via
  OS peer credentials (`SO_PEERCRED` / `LOCAL_PEERPID`).

  Every opened `SunxiCedar.Decoder` and `SunxiCedar.Encoder` is stamped with the
  owning worker's unique `worker_ref`. If the worker restarts under a supervisor,
  operations using stale handles cleanly fail with `%SunxiCedar.Error{reason: :stale_handle}`.
  """

  use GenServer

  import Bitwise

  alias SunxiCedar.{Error, NIF, Protocol}

  @default_request_timeout 30_000
  @max_timeout_ms 86_400_000
  @shutdown_timeout 2_000
  @sigterm_wait_ms 200
  @sigkill_wait_ms 50
  @max_mkdir_attempts 8
  @max_peer_accept_attempts 4
  @kill_paths ["/bin/kill", "/usr/bin/kill"]

  @type call_timeout :: :default | timeout()

  @type option ::
          {:name, GenServer.name() | nil}
          | {:lib_dir, String.t() | nil}
          | {:library_path, String.t() | nil}
          | {:worker_executable, String.t()}
          | {:request_timeout, timeout()}
          | {:verbose, boolean()}
          | {:allow_regular_fd, boolean()}

  defstruct [
    :worker_ref,
    :port,
    :os_pid,
    :fd_listen_sock,
    :fd_select_ref,
    :fd_sock,
    :fd_sock_path,
    :fd_sock_dir,
    :request_timeout,
    port_exit_status_received: false,
    next_req_id: 1
  ]

  @doc """
  Returns a supervisor child specification for `SunxiCedar.Worker`.
  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    id = Keyword.get(opts, :name) || __MODULE__

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc """
  Starts a linked `SunxiCedar.Worker` process.

  ## Options

    * `:name` - Optional `GenServer` registration name (`nil` omits registration).
    * `:lib_dir` (alias `:library_path`) - Directory containing CedarX `.so` files or
      explicit path to a shared library.
    * `:worker_executable` - Override path to `priv/sunxi_cedar_worker`.
    * `:request_timeout` - Default RPC timeout in milliseconds (`0..86_400_000`)
      or `:infinity` (default `30_000`).
    * `:verbose` - Route vendor library stdout to stderr instead of `/dev/null` (default `false`).
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    {gen_opts, worker_opts} = split_gen_opts(opts)
    GenServer.start_link(__MODULE__, worker_opts, gen_opts)
  end

  @doc false
  @spec start([option()]) :: GenServer.on_start()
  def start(opts \\ []) when is_list(opts) do
    {gen_opts, worker_opts} = split_gen_opts(opts)
    GenServer.start(__MODULE__, worker_opts, gen_opts)
  end

  @doc """
  Gracefully shuts down the worker process and releases all CedarX resources.
  """
  @spec stop(GenServer.server(), timeout()) :: :ok
  def stop(server, timeout \\ 5_000) do
    GenServer.stop(server, :normal, timeout)
  end

  @doc """
  Returns the default path to the compiled `priv/sunxi_cedar_worker` executable.
  """
  @spec default_worker_executable() :: String.t()
  def default_worker_executable do
    :sunxi_cedar
    |> :code.priv_dir()
    |> List.to_string()
    |> Path.join("sunxi_cedar_worker")
  end

  @doc """
  Checks worker liveness without forcing library initialization.
  """
  @spec ping(GenServer.server(), keyword() | call_timeout()) ::
          {:ok, map()} | {:error, Error.t()}
  def ping(server, opts \\ []) do
    with {:ok, timeout} <- parse_timeout_opt(opts) do
      rpc(server, :ping, :none, :empty, nil, timeout)
    end
  end

  @doc """
  Queries CedarX library load state, decoder/encoder readiness, and DMA-BUF socket availability.
  """
  @spec info(GenServer.server(), keyword() | call_timeout()) ::
          {:ok, map()} | {:error, Error.t()}
  def info(server, opts \\ []) do
    with {:ok, timeout} <- parse_timeout_opt(opts) do
      rpc(server, :info, :none, :empty, nil, timeout)
    end
  end

  @doc false
  @spec rpc(GenServer.server(), Protocol.op(), term(), term(), term(), call_timeout()) ::
          {:ok, term()} | {:error, Error.t()}
  def rpc(server, op, target, payload_spec, ctx \\ nil, timeout \\ :default) do
    deadline_ms = compute_deadline_ms(timeout)

    GenServer.call(
      server,
      {:rpc, op, target, payload_spec, ctx, timeout, deadline_ms},
      call_timeout(timeout)
    )
  end

  @doc false
  @spec parse_timeout_opt(keyword() | call_timeout()) ::
          {:ok, call_timeout()} | {:error, Error.t()}
  def parse_timeout_opt(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      validate_timeout_value(Keyword.get(opts, :timeout, :default))
    else
      {:error,
       Error.new(:invalid_options, stage: :worker, message: "Options must be a keyword list")}
    end
  end

  def parse_timeout_opt(timeout), do: validate_timeout_value(timeout)

  # GenServer callbacks

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, request_timeout} <-
           validate_request_timeout(Keyword.get(opts, :request_timeout, @default_request_timeout)),
         :ok <- validate_lib_dir_opt(opts),
         {:ok, state} <- open_os_port(opts, request_timeout) do
      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(
        {:rpc, op, target, payload_spec, ctx, timeout, deadline_ms},
        _from,
        %__MODULE__{} = state
      ) do
    case compute_effective_timeout(timeout, deadline_ms, state.request_timeout) do
      :expired ->
        {:reply,
         {:error,
          Error.new(:timeout, stage: :worker, message: "Request deadline expired before dispatch")},
         state}

      {:ok, effective_timeout} ->
        handle_rpc(op, target, payload_spec, ctx, effective_timeout, state)
    end
  end

  @impl true
  def handle_info({port, {:exit_status, status}}, %__MODULE__{port: port} = state) do
    {:stop, {:port_exited, status}, %{state | port: nil, port_exit_status_received: true}}
  end

  def handle_info({:EXIT, port, reason}, %__MODULE__{port: port} = state) do
    {:stop, {:port_exited, reason}, %{state | port: nil}}
  end

  def handle_info(
        {:"$socket", listen_sock, :select, select_ref},
        %__MODULE__{fd_listen_sock: listen_sock, fd_select_ref: select_ref} = state
      ) do
    {:noreply, accept_fd_socket_nowait(state, @max_peer_accept_attempts)}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(reason, %__MODULE__{} = state) do
    cleanup_resources(reason, state)
    :ok
  end

  # RPC execution

  defp handle_rpc(op, target, payload_spec, ctx, effective_timeout, state) do
    with {:ok, target_id} <- verify_target(target, state),
         {:ok, frame_fn, maybe_fd} <- build_frame(op, target_id, payload_spec) do
      if not is_port(state.port) do
        err = Error.new({:port_exited, :closed}, stage: :worker)
        {:stop, {:port_exited, :closed}, {:error, err}, state}
      else
        {req_id, state} = next_req_id(state)
        frame = frame_fn.(req_id)

        case maybe_send_fd(state, req_id, maybe_fd, effective_timeout) do
          {:ok, state, remaining_timeout} ->
            case dispatch(state, op, req_id, frame, ctx, remaining_timeout) do
              {:ok, result, new_state} ->
                {result, new_state} = stamp_result(op, result, new_state)
                {:reply, {:ok, result}, new_state}

              {:error, %Error{reason: {:port_exited, _} = stop_reason} = err, new_state} ->
                {:stop, stop_reason, {:error, err}, new_state}

              {:error, %Error{reason: :timeout} = err, new_state} ->
                {:stop, :port_timeout, {:error, err}, new_state}

              {:error, %Error{reason: {:req_id_mismatch, _} = stop_reason} = err, new_state} ->
                {:stop, stop_reason, {:error, err}, new_state}

              {:error, %Error{reason: :malformed_response} = err, new_state} ->
                {:stop, :malformed_response, {:error, err}, new_state}

              {:error, %Error{reason: :dmabuf_desync} = err, new_state} ->
                {:stop, :dmabuf_desync, {:error, err}, new_state}

              {:error, %Error{} = err, new_state} ->
                {:reply, {:error, err}, new_state}
            end

          {:fatal, stop_reason, %Error{} = err, new_state} ->
            {:stop, stop_reason, {:error, err}, new_state}

          {:error, %Error{} = err, new_state} ->
            {:reply, {:error, err}, new_state}
        end
      end
    else
      {:error, %Error{} = err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp verify_target(:none, _state), do: {:ok, nil}

  defp verify_target({:handle, id, expected_ref}, %__MODULE__{worker_ref: worker_ref}) do
    if expected_ref == worker_ref do
      {:ok, id}
    else
      {:error, Error.new(:stale_handle, stage: :worker)}
    end
  end

  defp build_frame(:ping, _id, :empty), do: {:ok, &Protocol.encode_ping/1, nil}
  defp build_frame(:info, _id, :empty), do: {:ok, &Protocol.encode_info/1, nil}

  defp build_frame(:dec_open, _id, {codec, fmt, w, h, vbv, smooth}) do
    {:ok, fn req_id -> Protocol.encode_dec_open(req_id, codec, fmt, w, h, vbv, smooth) end, nil}
  end

  defp build_frame(:dec_push, id, {pts, flags, data}) do
    {:ok, fn req_id -> Protocol.encode_dec_push(req_id, id, pts, flags, data) end, nil}
  end

  defp build_frame(:dec_flush, id, :empty) do
    {:ok, fn req_id -> Protocol.encode_dec_flush(req_id, id) end, nil}
  end

  defp build_frame(:dec_close, id, :empty) do
    {:ok, fn req_id -> Protocol.encode_dec_close(req_id, id) end, nil}
  end

  defp build_frame(
         :enc_open,
         _id,
         {codec, in_fmt, w, h, fps, bitrate, gop, quality, qp_min, qp_max, qp_init, profile,
          level}
       ) do
    {:ok,
     fn req_id ->
       Protocol.encode_enc_open(
         req_id,
         codec,
         in_fmt,
         w,
         h,
         fps,
         bitrate,
         gop,
         quality,
         qp_min,
         qp_max,
         qp_init,
         profile,
         level
       )
     end, nil}
  end

  defp build_frame(:enc_encode, id, {pts, flags, data}) do
    {:ok, fn req_id -> Protocol.encode_enc_encode(req_id, id, pts, flags, data) end, nil}
  end

  defp build_frame(:enc_encode_dmabuf, id, {pts, flags, fd_spec, buf_size}) do
    {:ok, fn req_id -> Protocol.encode_enc_encode_dmabuf(req_id, id, pts, flags, buf_size) end,
     fd_spec}
  end

  defp build_frame(:enc_close, id, :empty) do
    {:ok, fn req_id -> Protocol.encode_enc_close(req_id, id) end, nil}
  end

  defp stamp_result(:dec_open, dec_id, state), do: {{dec_id, state.worker_ref}, state}
  defp stamp_result(:enc_open, {enc_id, hdr}, state), do: {{enc_id, hdr, state.worker_ref}, state}
  defp stamp_result(_op, result, state), do: {result, state}

  defp dispatch(%__MODULE__{port: nil} = state, _op, _req_id, _frame, _ctx, _timeout) do
    {:error, Error.new({:port_exited, :closed}, stage: :worker), state}
  end

  defp dispatch(%__MODULE__{port: port} = state, op, req_id, frame, ctx, timeout) do
    try do
      Port.command(port, frame)
    catch
      :error, reason ->
        {:error, Error.new({:port_exited, reason}, stage: :worker), %{state | port: nil}}
    else
      _ ->
        receive do
          {^port, {:data, response_frame}} ->
            decode_and_match(op, req_id, response_frame, ctx, state)

          {^port, {:exit_status, status}} ->
            {:error, Error.new({:port_exited, status}, stage: :worker),
             %{state | port: nil, port_exit_status_received: true}}

          {:EXIT, ^port, reason} ->
            {:error, Error.new({:port_exited, reason}, stage: :worker), %{state | port: nil}}
        after
          timeout ->
            {:error, Error.new(:timeout, stage: :worker), state}
        end
    end
  end

  defp decode_and_match(op, req_id, response_frame, ctx, state) do
    case Protocol.decode_response(op, response_frame, ctx) do
      {:ok, ^req_id, value} ->
        {:ok, value, state}

      {:error, ^req_id, %Error{} = err} ->
        {:error, err, state}

      {:ok, other_id, _value} ->
        {:error,
         Error.new({:req_id_mismatch, expected: req_id, actual: other_id}, stage: :protocol),
         state}

      {:error, other_id, _err} when not is_nil(other_id) and other_id != req_id ->
        {:error,
         Error.new({:req_id_mismatch, expected: req_id, actual: other_id}, stage: :protocol),
         state}

      {:error, _id, %Error{} = err} ->
        {:error, err, state}
    end
  end

  # OS port & AF_UNIX SCM_RIGHTS channel management

  defp open_os_port(opts, request_timeout) do
    exe = Keyword.get(opts, :worker_executable, default_worker_executable())

    case File.stat(exe) do
      {:ok, %File.Stat{type: :regular, mode: mode}} when (mode &&& 0o111) != 0 ->
        {fd_state, extra_args} = setup_fd_listener()
        args = build_port_args(opts) ++ extra_args
        env_opt = build_port_env_opt(opts)

        port_opts =
          [
            :binary,
            {:packet, 4},
            :exit_status,
            :use_stdio,
            {:args, args}
          ] ++ env_opt

        try do
          port = Port.open({:spawn_executable, exe}, port_opts)

          os_pid =
            case Port.info(port, :os_pid) do
              {:os_pid, pid} when is_integer(pid) -> pid
              _ -> nil
            end

          state = %__MODULE__{
            worker_ref: make_ref(),
            port: port,
            os_pid: os_pid,
            fd_listen_sock: fd_state.listen_sock,
            fd_select_ref: nil,
            fd_sock: nil,
            fd_sock_path: fd_state.sock_path,
            fd_sock_dir: fd_state.sock_dir,
            request_timeout: request_timeout
          }

          {:ok, accept_fd_socket_nowait(state, @max_peer_accept_attempts)}
        rescue
          e ->
            safe_close_socket(fd_state.listen_sock)
            safe_remove_sock_files(fd_state.sock_path, fd_state.sock_dir)
            {:error, {:port_open_failed, Exception.message(e)}}
        catch
          kind, reason ->
            safe_close_socket(fd_state.listen_sock)
            safe_remove_sock_files(fd_state.sock_path, fd_state.sock_dir)
            {:error, {:port_open_failed, {kind, reason}}}
        end

      {:ok, %File.Stat{type: :regular}} ->
        {:error, {:worker_executable_not_executable, exe}}

      _ ->
        {:error, {:worker_executable_not_found, exe}}
    end
  end

  defp validate_lib_dir_opt(opts) do
    lib_dir = Keyword.get(opts, :lib_dir, Keyword.get(opts, :library_path))

    case lib_dir do
      nil ->
        :ok

      path when is_binary(path) ->
        if :binary.match(path, <<0>>) == :nomatch and not String.contains?(path, ":") do
          :ok
        else
          {:error, {:invalid_lib_dir, path}}
        end

      other ->
        {:error, {:invalid_lib_dir, other}}
    end
  end

  defp build_port_args(opts) do
    lib_dir = Keyword.get(opts, :lib_dir, Keyword.get(opts, :library_path))

    args =
      case lib_dir do
        path when is_binary(path) and byte_size(path) > 0 ->
          ["--lib-dir", path]

        _ ->
          []
      end

    if Keyword.get(opts, :verbose, false) do
      args ++ ["--verbose"]
    else
      args
    end
  end

  defp build_port_env_opt(opts) do
    lib_dir = Keyword.get(opts, :lib_dir, Keyword.get(opts, :library_path))

    lib_entries =
      case lib_dir do
        path when is_binary(path) and byte_size(path) > 0 ->
          dir =
            cond do
              File.dir?(path) -> path
              String.contains?(path, "/") -> Path.dirname(path)
              true -> nil
            end

          if is_binary(dir) and dir != "." do
            env_var =
              if :os.type() == {:unix, :darwin}, do: "DYLD_LIBRARY_PATH", else: "LD_LIBRARY_PATH"

            val =
              case System.get_env(env_var) do
                nil -> dir
                "" -> dir
                existing -> dir <> ":" <> existing
              end

            [{String.to_charlist(env_var), String.to_charlist(val)}]
          else
            []
          end

        _ ->
          []
      end

    regular_fd_entries =
      if Keyword.get(opts, :allow_regular_fd, false) == true do
        [{~c"SUNXI_CEDAR_ALLOW_REGULAR_FD", ~c"1"}]
      else
        []
      end

    case lib_entries ++ regular_fd_entries do
      [] -> []
      entries -> [{:env, entries}]
    end
  end

  defp setup_fd_listener do
    empty = %{listen_sock: nil, sock_path: nil, sock_dir: nil}

    base_tmp =
      case System.tmp_dir() do
        dir when is_binary(dir) and byte_size(dir) <= 60 -> dir
        _ -> "/tmp"
      end

    with {:ok, sock_dir} <- create_private_sock_dir(base_tmp, @max_mkdir_attempts),
         sock_path <- Path.join(sock_dir, "s"),
         {:ok, listen, sock_type_str} <- open_local_listen_socket() do
      with :ok <- :socket.bind(listen, %{family: :local, path: sock_path}),
           :ok <- File.chmod(sock_path, 0o600),
           :ok <- :socket.listen(listen, 1) do
        extra_args = ["--fd-socket", sock_path, "--fd-socket-type", sock_type_str]
        {%{listen_sock: listen, sock_path: sock_path, sock_dir: sock_dir}, extra_args}
      else
        _ ->
          safe_close_socket(listen)
          safe_remove_sock_files(sock_path, sock_dir)
          {empty, []}
      end
    else
      _ ->
        {empty, []}
    end
  end

  defp create_private_sock_dir(_base_tmp, 0), do: {:error, :eexist}

  defp create_private_sock_dir(base_tmp, attempts) do
    token = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    sock_dir = Path.join(base_tmp, "sc_#{token}")

    case File.mkdir(sock_dir) do
      :ok ->
        with {:ok, %File.Stat{type: :directory}} <- File.lstat(sock_dir),
             :ok <- File.chmod(sock_dir, 0o700) do
          {:ok, sock_dir}
        else
          err ->
            _ = File.rmdir(sock_dir)
            {:error, err}
        end

      {:error, :eexist} ->
        create_private_sock_dir(base_tmp, attempts - 1)

      {:error, _} = err ->
        err
    end
  end

  defp open_local_listen_socket do
    case :socket.open(:local, :seqpacket, :default) do
      {:ok, sock} ->
        {:ok, sock, "seqpacket"}

      {:error, :eprotonosupport} ->
        case :socket.open(:local, :stream, :default) do
          {:ok, sock} -> {:ok, sock, "stream"}
          err -> err
        end

      err ->
        err
    end
  end

  defp accept_fd_socket_nowait(%__MODULE__{fd_listen_sock: nil} = state, _tries), do: state
  defp accept_fd_socket_nowait(state, 0), do: close_listen_state(state)

  defp accept_fd_socket_nowait(%__MODULE__{fd_listen_sock: listen} = state, tries) do
    case :socket.accept(listen, :nowait) do
      {:ok, fd_sock} ->
        case verify_fd_peer(fd_sock, state.os_pid) do
          :ok ->
            safe_close_socket(listen)
            safe_remove_sock_files(state.fd_sock_path, state.fd_sock_dir)

            %{
              state
              | fd_sock: fd_sock,
                fd_listen_sock: nil,
                fd_select_ref: nil,
                fd_sock_path: nil,
                fd_sock_dir: nil
            }

          {:error, _} ->
            safe_close_socket(fd_sock)
            accept_fd_socket_nowait(state, tries - 1)
        end

      {:select, {:select_info, :accept, new_ref}} ->
        %{state | fd_select_ref: new_ref}

      {:error, _} ->
        close_listen_state(state)
    end
  end

  defp close_listen_state(%__MODULE__{} = state) do
    safe_close_socket(state.fd_listen_sock)
    safe_remove_sock_files(state.fd_sock_path, state.fd_sock_dir)

    %{
      state
      | fd_listen_sock: nil,
        fd_select_ref: nil,
        fd_sock_path: nil,
        fd_sock_dir: nil
    }
  end

  defp verify_fd_peer(fd_sock, expected_os_pid)
       when is_integer(expected_os_pid) and expected_os_pid > 0 do
    if NIF.loaded?() do
      case :socket.getopt(fd_sock, {:otp, :fd}) do
        {:ok, os_fd} when is_integer(os_fd) ->
          case NIF.unix_peer_cred(os_fd) do
            {:ok, {peer_pid, peer_uid}} ->
              own_uid = NIF.unix_euid()

              if peer_pid == expected_os_pid and peer_uid == own_uid do
                :ok
              else
                {:error, {:peer_cred_mismatch, peer_pid, peer_uid}}
              end

            {:error, :unsupported_platform} ->
              :ok

            {:error, reason} ->
              {:error, {:peer_cred_error, reason}}
          end

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  defp verify_fd_peer(_fd_sock, _expected_os_pid), do: :ok

  defp ensure_fd_sock_ready(%__MODULE__{fd_sock: fd_sock} = state, timeout)
       when not is_nil(fd_sock) do
    {:ok, state, timeout}
  end

  defp ensure_fd_sock_ready(%__MODULE__{fd_listen_sock: listen} = state, timeout)
       when not is_nil(listen) do
    state = cancel_accept_select(state)

    wait_budget_ms =
      case timeout do
        :infinity -> 2_000
        ms when is_integer(ms) -> min(ms, 2_000)
      end

    started_ms = System.monotonic_time(:millisecond)
    accept_deadline_ms = started_ms + wait_budget_ms

    case blocking_accept_verified_peer(
           listen,
           state.os_pid,
           accept_deadline_ms,
           @max_peer_accept_attempts
         ) do
      {:ok, fd_sock} ->
        safe_close_socket(listen)
        safe_remove_sock_files(state.fd_sock_path, state.fd_sock_dir)

        new_state = %{
          state
          | fd_sock: fd_sock,
            fd_listen_sock: nil,
            fd_select_ref: nil,
            fd_sock_path: nil,
            fd_sock_dir: nil
        }

        elapsed_ms = max(System.monotonic_time(:millisecond) - started_ms, 0)

        case deduct_timeout(timeout, elapsed_ms) do
          :expired ->
            {:error,
             Error.new(:timeout,
               stage: :dmabuf,
               message: "RPC timeout expired waiting for fd socket"
             ), new_state}

          {:ok, remaining} ->
            {:ok, new_state, remaining}
        end

      {:error, :timeout} ->
        rearmed_state = accept_fd_socket_nowait(state, @max_peer_accept_attempts)

        if rearmed_state.fd_sock != nil do
          elapsed_ms = max(System.monotonic_time(:millisecond) - started_ms, 0)

          case deduct_timeout(timeout, elapsed_ms) do
            :expired ->
              {:error,
               Error.new(:timeout,
                 stage: :dmabuf,
                 message: "RPC timeout expired waiting for fd socket"
               ), rearmed_state}

            {:ok, remaining} ->
              {:ok, rearmed_state, remaining}
          end
        else
          {:error,
           Error.new(:dmabuf_failed,
             stage: :dmabuf,
             message: "DMA-BUF fd socket not connected (:timeout)"
           ), rearmed_state}
        end

      {:error, reason} ->
        {:error,
         Error.new(:dmabuf_failed,
           stage: :dmabuf,
           message: "DMA-BUF fd socket not connected (#{inspect(reason)})"
         ), close_listen_state(state)}
    end
  end

  defp ensure_fd_sock_ready(state, _timeout) do
    {:error, Error.new(:not_supported, stage: :dmabuf, message: "DMA-BUF fd channel unavailable"),
     state}
  end

  defp blocking_accept_verified_peer(_listen, _os_pid, _deadline_ms, 0), do: {:error, :timeout}

  defp blocking_accept_verified_peer(listen, os_pid, deadline_ms, tries) do
    rem_ms = deadline_ms - System.monotonic_time(:millisecond)

    if rem_ms <= 0 do
      {:error, :timeout}
    else
      case :socket.accept(listen, rem_ms) do
        {:ok, fd_sock} ->
          case verify_fd_peer(fd_sock, os_pid) do
            :ok ->
              {:ok, fd_sock}

            {:error, _} ->
              safe_close_socket(fd_sock)
              blocking_accept_verified_peer(listen, os_pid, deadline_ms, tries - 1)
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp cancel_accept_select(%__MODULE__{fd_listen_sock: listen, fd_select_ref: ref} = state)
       when not is_nil(listen) and not is_nil(ref) do
    try do
      _ = :socket.cancel(listen, {:select_info, :accept, ref})
    catch
      _, _ -> :ok
    end

    %{state | fd_select_ref: nil}
  end

  defp cancel_accept_select(state), do: state

  defp maybe_send_fd(state, _req_id, nil, timeout), do: {:ok, state, timeout}

  defp maybe_send_fd(state, req_id, fd_spec, timeout) do
    with {:ok, state, remaining_timeout} <- ensure_fd_sock_ready(state, timeout) do
      case send_fd_spec(state.fd_sock, req_id, fd_spec, remaining_timeout) do
        :ok ->
          {:ok, state, remaining_timeout}

        {:fatal, stop_reason, %Error{} = err} ->
          {:fatal, stop_reason, err, state}

        {:error, %Error{} = err} ->
          {:error, err, state}
      end
    end
  end

  defp send_fd_spec(fd_sock, req_id, {:owned_dmabuf, buf_ref}, timeout) do
    if not NIF.loaded?() do
      {:error, Error.new(:nif_not_loaded, stage: :dmabuf)}
    else
      case NIF.dmabuf_dup_fd(buf_ref) do
        {:ok, dup_fd} ->
          try do
            do_sendmsg_fd(fd_sock, req_id, dup_fd, timeout)
          after
            _ = NIF.close_raw_fd(dup_fd)
          end

        {:error, reason} ->
          {:error, Error.from_nif(reason, :dmabuf)}
      end
    end
  end

  defp send_fd_spec(fd_sock, req_id, raw_fd, timeout) when is_integer(raw_fd) do
    do_sendmsg_fd(fd_sock, req_id, raw_fd, timeout)
  end

  defp do_sendmsg_fd(fd_sock, req_id, fd, timeout) do
    msg = %{
      iov: [<<req_id::unsigned-big-32>>],
      ctrl: [%{level: :socket, type: :rights, data: <<fd::native-signed-32>>}]
    }

    case :socket.sendmsg(fd_sock, msg, [], timeout) do
      :ok ->
        :ok

      {:ok, _rest} ->
        {:fatal, :dmabuf_desync,
         Error.new(:dmabuf_desync,
           stage: :dmabuf,
           message: "Partial SCM_RIGHTS sendmsg write desynchronized fd socket"
         )}

      {:error, :timeout} ->
        {:fatal, :port_timeout,
         Error.new(:timeout, stage: :dmabuf, message: "SCM_RIGHTS sendmsg timed out")}

      {:error, reason} ->
        {:error,
         Error.new(:dmabuf_failed,
           stage: :dmabuf,
           message: "SCM_RIGHTS sendmsg failed: #{inspect(reason)}"
         )}
    end
  end

  # Cleanup & process termination

  defp cleanup_resources(reason, %__MODULE__{} = state) do
    if hard_shutdown_reason?(reason) do
      # Close fd_sock BEFORE hard termination so a worker blocked in recvmsg/poll unblocks immediately
      safe_close_socket(state.fd_sock)
      safe_close_socket(state.fd_listen_sock)
      safe_remove_sock_files(state.fd_sock_path, state.fd_sock_dir)

      cond do
        is_port(state.port) ->
          hard_terminate_port(state.port, state.os_pid)

        not state.port_exit_status_received and is_integer(state.os_pid) ->
          escalate_signals(nil, state.os_pid)

        true ->
          :ok
      end
    else
      if is_port(state.port) do
        graceful_terminate_port(state.port, state.os_pid)
      end

      safe_close_socket(state.fd_sock)
      safe_close_socket(state.fd_listen_sock)
      safe_remove_sock_files(state.fd_sock_path, state.fd_sock_dir)
    end

    :ok
  end

  defp hard_shutdown_reason?(:port_timeout), do: true
  defp hard_shutdown_reason?(:malformed_response), do: true
  defp hard_shutdown_reason?(:dmabuf_desync), do: true
  defp hard_shutdown_reason?({:req_id_mismatch, _}), do: true
  defp hard_shutdown_reason?({:port_exited, _}), do: true
  defp hard_shutdown_reason?(_), do: false

  defp graceful_terminate_port(port, os_pid) do
    try do
      if Port.info(port) != nil do
        Port.command(port, Protocol.encode_shutdown(0))

        case wait_for_port_exit(port, @shutdown_timeout) do
          :exited -> :ok
          :timeout -> escalate_signals(port, os_pid)
        end

        if Port.info(port) != nil do
          Port.close(port)
        end
      end
    catch
      :error, _ -> :ok
    end
  end

  defp hard_terminate_port(port, os_pid) do
    try do
      if Port.info(port) != nil do
        escalate_signals(port, os_pid)

        if Port.info(port) != nil do
          Port.close(port)
        end
      end
    catch
      :error, _ -> :ok
    end
  end

  defp escalate_signals(port, os_pid) when is_port(port) do
    if port_still_alive?(port) do
      signal_os_pid(os_pid, "TERM")

      case wait_for_port_exit(port, @sigterm_wait_ms) do
        :exited ->
          :ok

        :timeout ->
          if port_still_alive?(port) do
            signal_os_pid(os_pid, "KILL")
            _ = wait_for_port_exit(port, @sigkill_wait_ms)
          end

          :ok
      end
    else
      :ok
    end
  end

  defp escalate_signals(nil, os_pid) when is_integer(os_pid) and os_pid > 0 do
    signal_os_pid(os_pid, "TERM")
    Process.sleep(@sigterm_wait_ms)
    signal_os_pid(os_pid, "KILL")
    :ok
  end

  defp escalate_signals(_, _), do: :ok

  defp port_still_alive?(port) when is_port(port) do
    if Port.info(port) == nil do
      false
    else
      receive do
        {^port, {:exit_status, _}} -> false
        {:EXIT, ^port, _} -> false
      after
        0 -> true
      end
    end
  end

  defp wait_for_port_exit(port, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_port_exit(port, deadline)
  end

  defp do_wait_for_port_exit(port, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      :timeout
    else
      receive do
        {^port, {:exit_status, _}} -> :exited
        {:EXIT, ^port, _} -> :exited
        {^port, {:data, _}} -> do_wait_for_port_exit(port, deadline)
      after
        remaining -> :timeout
      end
    end
  end

  defp signal_os_pid(os_pid, sig) when is_integer(os_pid) and os_pid > 0 do
    case Enum.find(@kill_paths, &File.regular?/1) do
      nil ->
        :ok

      kill_bin ->
        try do
          System.cmd(kill_bin, ["-#{sig}", Integer.to_string(os_pid)], stderr_to_stdout: true)
        rescue
          _ -> :ok
        end

        :ok
    end
  end

  defp signal_os_pid(_, _), do: :ok

  defp safe_close_socket(nil), do: :ok

  defp safe_close_socket(sock) do
    try do
      :socket.close(sock)
    catch
      _, _ -> :ok
    end

    :ok
  end

  defp safe_remove_sock_files(sock_path, sock_dir) do
    if is_binary(sock_path), do: File.rm(sock_path)
    if is_binary(sock_dir), do: File.rmdir(sock_dir)
    :ok
  end

  # Option, sequence & timeout helpers

  defp split_gen_opts(opts) do
    case Keyword.pop(opts, :name) do
      {nil, rest} -> {[], rest}
      {name, rest} -> {[name: name], rest}
    end
  end

  defp next_req_id(%__MODULE__{next_req_id: req_id} = state) do
    next_id = if req_id == 0xFFFFFFFF, do: 1, else: req_id + 1
    {req_id, %{state | next_req_id: next_id}}
  end

  defp validate_request_timeout(:infinity), do: {:ok, :infinity}

  defp validate_request_timeout(ms)
       when is_integer(ms) and ms >= 0 and ms <= @max_timeout_ms,
       do: {:ok, ms}

  defp validate_request_timeout(other), do: {:error, {:invalid_request_timeout, other}}

  defp validate_timeout_value(:default), do: {:ok, :default}
  defp validate_timeout_value(:infinity), do: {:ok, :infinity}

  defp validate_timeout_value(ms)
       when is_integer(ms) and ms >= 0 and ms <= @max_timeout_ms,
       do: {:ok, ms}

  defp validate_timeout_value(other) do
    {:error,
     Error.new(:invalid_options, stage: :worker, message: "Invalid :timeout: #{inspect(other)}")}
  end

  defp call_timeout(:infinity), do: :infinity
  defp call_timeout(:default), do: :infinity
  defp call_timeout(ms) when is_integer(ms) and ms >= 0, do: ms + 5_000

  defp compute_deadline_ms(ms) when is_integer(ms) and ms >= 0 do
    System.monotonic_time(:millisecond) + ms
  end

  defp compute_deadline_ms(_), do: nil

  defp compute_effective_timeout(:default, _deadline_ms, request_timeout) do
    case request_timeout do
      0 -> :expired
      tmo -> {:ok, tmo}
    end
  end

  defp compute_effective_timeout(:infinity, _deadline_ms, _request_timeout), do: {:ok, :infinity}
  defp compute_effective_timeout(0, _deadline_ms, _request_timeout), do: :expired

  defp compute_effective_timeout(_ms, deadline_ms, _request_timeout)
       when is_integer(deadline_ms) do
    remaining = deadline_ms - System.monotonic_time(:millisecond)
    if remaining <= 0, do: :expired, else: {:ok, remaining}
  end

  defp deduct_timeout(:infinity, _elapsed_ms), do: {:ok, :infinity}

  defp deduct_timeout(ms, elapsed_ms) when is_integer(ms) do
    remaining = ms - elapsed_ms
    if remaining <= 0, do: :expired, else: {:ok, remaining}
  end
end
