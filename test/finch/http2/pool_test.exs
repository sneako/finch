defmodule Finch.HTTP2.PoolTest do
  use ExUnit.Case

  import Mint.HTTP2.Frame

  alias Finch.HTTP2.Pool
  alias Finch.MockHTTP2Server

  @pdict_key {__MODULE__, :http2_test_server}

  defmacrop assert_recv_frames(frames) when is_list(frames) do
    quote do: unquote(frames) = recv_next_frames(unquote(length(frames)))
  end

  @moduletag :capture_log

  setup do
    us = self()

    listener = spawn(fn -> listener(us) end)
    Process.register(listener, __MODULE__)

    start_supervised({Registry, keys: :unique, name: :test, listeners: [__MODULE__]})

    request = %{
      scheme: :https,
      method: "GET",
      path: "/",
      query: nil,
      host: "localhost",
      port: nil,
      headers: [],
      body: nil
    }

    on_exit(fn ->
      Process.unregister(__MODULE__)
      Process.exit(listener, :stop)
    end)

    {:ok, request: request}
  end

  def start_pool(port, pool_opts \\ []) do
    defaults =
      %{
        conn_opts: [transport_opts: [verify: :verify_none]],
        start_pool_metrics?: false,
        count: 1,
        wait_for_server_settings?: false,
        ping_interval: :infinity,
        max_connection_age: :infinity,
        max_connection_age_jitter: 0
      }

    pool = Finch.Pool.from_name({:https, "localhost", port, :default})
    config = Enum.into(pool_opts, defaults)
    # Under the test supervisor, the pool stops, and unregisters, before this
    # test's Registry and listener. Linked to the test process, it could
    # unregister after the next test started its own, and that test would
    # receive the {:unregister, ...} message.
    start_supervised(%{
      id: make_ref(),
      start: {Pool, :start_link, [{pool, :pool_name, :test, config, 1}]},
      restart: :temporary
    })
  end

  describe "request body flow control" do
    for {kind, body} <- [
          binary: "request body",
          iodata: ["request", [" body"]],
          stream: {:stream, ["", "request", [], " body", ""]}
        ] do
      test "#{kind} body waits for a window without sending empty DATA", %{request: req} do
        {:ok, pool} =
          start_server_and_connect_with([server_settings: [initial_window_size: 0]], fn port ->
            start_pool(port)
          end)

        ref = Pool.async_request(pool, %{req | body: unquote(Macro.escape(body))}, nil, [])
        assert_recv_frames([headers(stream_id: stream_id)])

        # Unrelated incoming frames must not cause blocked bodies to send empty DATA.
        for opaque_data <- ["ping0001", "ping0002", "ping0003"] do
          server_send_frames([ping(opaque_data: opaque_data)])
          ack = set_flags(:ping, [:ack])
          assert_recv_frames([ping(opaque_data: ^opaque_data, flags: ^ack)])
        end

        server_send_frames([window_update(stream_id: stream_id, window_size_increment: 100)])
        end_stream = set_flags(:data, [:end_stream])

        assert_recv_frames([
          data(stream_id: ^stream_id, data: "request body", flags: 0),
          data(stream_id: ^stream_id, data: "", flags: ^end_stream)
        ])

        hbf = server_encode_headers([{":status", "200"}])

        server_send_frames([
          headers(
            stream_id: stream_id,
            hbf: hbf,
            flags: set_flags(:headers, [:end_headers, :end_stream])
          )
        ])

        assert_receive {^ref, :done}
      end
    end

    for {kind, body} <- [
          binary: "",
          list: [],
          nested_iodata: ["", []],
          stream: {:stream, ["", []]}
        ] do
      test "empty #{kind} body sends only the terminal DATA frame", %{request: req} do
        {:ok, pool} =
          start_server_and_connect_with([server_settings: [initial_window_size: 0]], fn port ->
            start_pool(port)
          end)

        ref = Pool.async_request(pool, %{req | body: unquote(Macro.escape(body))}, nil, [])
        end_stream = set_flags(:data, [:end_stream])

        assert_recv_frames([
          headers(stream_id: stream_id),
          data(stream_id: stream_id, data: "", flags: ^end_stream)
        ])

        hbf = server_encode_headers([{":status", "200"}])

        server_send_frames([
          headers(
            stream_id: stream_id,
            hbf: hbf,
            flags: set_flags(:headers, [:end_headers, :end_stream])
          )
        ])

        assert_receive {^ref, :done}
      end
    end

    test "a partially sent body waits until the stream window reopens", %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with([server_settings: [initial_window_size: 3]], fn port ->
          start_pool(port)
        end)

      ref = Pool.async_request(pool, %{req | body: "request body"}, nil, [])

      assert_recv_frames([
        headers(stream_id: stream_id),
        data(stream_id: stream_id, data: "req", flags: 0)
      ])

      server_send_frames([ping(opaque_data: "blocked!")])
      ack = set_flags(:ping, [:ack])
      assert_recv_frames([ping(flags: ^ack)])

      server_send_frames([window_update(stream_id: stream_id, window_size_increment: 9)])
      end_stream = set_flags(:data, [:end_stream])
      assert_recv_frames([data(stream_id: ^stream_id, data: "uest body", flags: 0)])
      server_send_frames([ping(opaque_data: "finish!!")])

      assert_recv_frames([
        ping(flags: ^ack),
        data(stream_id: ^stream_id, data: "", flags: ^end_stream)
      ])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(
          stream_id: stream_id,
          hbf: hbf,
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      assert_receive {^ref, :done}
    end

    test "a SETTINGS reduction can make the stream window negative", %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with([server_settings: [initial_window_size: 3]], fn port ->
          start_pool(port)
        end)

      ref = Pool.async_request(pool, %{req | body: "request body"}, nil, [])

      assert_recv_frames([
        headers(stream_id: stream_id),
        data(stream_id: stream_id, data: "req", flags: 0)
      ])

      server_send_frames([settings(params: [initial_window_size: 0])])
      ack = set_flags(:settings, [:ack])
      assert_recv_frames([settings(flags: ^ack)])
      refute_receive {^ref, {:error, _}}

      server_send_frames([window_update(stream_id: stream_id, window_size_increment: 13)])
      end_stream = set_flags(:data, [:end_stream])

      assert_recv_frames([
        data(stream_id: ^stream_id, data: "uest body", flags: 0),
        data(stream_id: ^stream_id, data: "", flags: ^end_stream)
      ])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(
          stream_id: stream_id,
          hbf: hbf,
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      assert_receive {^ref, :done}
    end

    test "concurrent bodies wait when the connection window is exhausted", %{request: req} do
      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)
      body = String.duplicate("x", 32_768)
      end_stream = set_flags(:data, [:end_stream])
      _ref1 = Pool.async_request(pool, %{req | body: body}, nil, [])
      first_frames = recv_next_frames(4)
      [headers(stream_id: stream1) | _] = first_frames
      assert Enum.count(first_frames, &match?(data(flags: ^end_stream), &1)) == 1

      ref2 = Pool.async_request(pool, %{req | body: body}, nil, [])
      second_frames = recv_next_frames(3)
      [headers(stream_id: stream2) | _] = second_frames
      ref3 = Pool.async_request(pool, %{req | body: body}, nil, [])
      assert_recv_frames([headers(stream_id: stream3)])

      server_send_frames([ping(opaque_data: "blocked!")])
      ack = set_flags(:ping, [:ack])
      assert_recv_frames([ping(flags: ^ack)])

      server_send_frames([window_update(stream_id: 0, window_size_increment: 32_770)])
      # The large body is split at Mint's max frame size, with one terminal frame per stream.
      resumed = recv_next_frames(5)
      all_frames = first_frames ++ second_frames ++ resumed

      for stream_id <- [stream1, stream2, stream3] do
        chunks = for data(stream_id: ^stream_id, data: chunk) <- all_frames, do: chunk
        assert IO.iodata_to_binary(chunks) == body
      end

      for data(data: "", flags: flags) <- all_frames, do: assert(flags == end_stream)

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames(
        for stream_id <- [stream1, stream2, stream3] do
          headers(
            stream_id: stream_id,
            hbf: hbf,
            flags: set_flags(:headers, [:end_headers, :end_stream])
          )
        end
      )

      assert_receive {^ref2, :done}
      assert_receive {^ref3, :done}
    end
  end

  describe "connection error cleanup" do
    test "disconnect clears references and metrics before the same pool reconnects", %{
      request: req
    } do
      Finch.PoolMetrics.new(:test)

      {:ok, pool} =
        start_server_and_connect_with(fn port -> start_pool(port, start_pool_metrics?: true) end)

      refs = for _ <- 1..3, do: Pool.async_request(pool, req, nil, [])
      assert_recv_frames([headers(), headers(), headers()])
      {_state, before} = :sys.get_state(pool)
      old_mint_ref = Map.values(before.refs) |> hd()
      assert map_size(before.refs) == 3

      assert {:ok, [%{in_flight_requests: 3}]} =
               Finch.HTTP2.PoolMetrics.get_pool_status(:test, :pool_name)

      :ok = :ssl.close(server_socket())

      for ref <- refs,
          do: assert_receive({^ref, {:error, %Finch.Error{reason: :connection_closed}}})

      assert_unregistered()

      assert {:disconnected,
              %{
                requests: %{} = requests,
                refs: %{} = remaining_refs,
                requests_by_pid: %{} = callers
              }} = :sys.get_state(pool)

      assert requests == %{} && remaining_refs == %{} && callers == %{}

      assert {:ok, [%{in_flight_requests: 0}]} =
               Finch.HTTP2.PoolMetrics.get_pool_status(:test, :pool_name)

      server = Process.get(@pdict_key) |> MockHTTP2Server.accept_socket()
      Process.put(@pdict_key, server)
      assert_registered()
      {:connected, data} = :sys.get_state(pool)
      assert data.refs == %{} && data.requests_by_pid == %{}
      # A timeout queued before disconnection must not decrement the new connection's metrics.
      Pool.connected({:timeout, {:request_timeout, old_mint_ref}}, nil, data)

      assert {:ok, [%{in_flight_requests: 0}]} =
               Finch.HTTP2.PoolMetrics.get_pool_status(:test, :pool_name)

      ref = Pool.async_request(pool, req, nil, [])
      assert_recv_frames([headers(stream_id: stream_id)])
      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(
          stream_id: stream_id,
          hbf: hbf,
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      assert_receive {^ref, :done}

      assert {:ok, [%{in_flight_requests: 0}]} =
               Finch.HTTP2.PoolMetrics.get_pool_status(:test, :pool_name)
    end

    for kind <- [:sync, :async] do
      test "socket closure during #{kind} body transmission releases the caller", %{request: req} do
        {:ok, pool} =
          start_server_and_connect_with([server_settings: [initial_window_size: 0]], fn port ->
            start_pool(port)
          end)

        req = %{req | body: "blocked body"}

        caller =
          case unquote(kind) do
            :sync -> Task.async(fn -> request(pool, req, []) end)
            :async -> Pool.async_request(pool, req, nil, [])
          end

        assert_recv_frames([headers()])
        :ok = :ssl.close(server_socket())

        case unquote(kind) do
          :sync ->
            assert {:error, %Finch.Error{reason: :connection_closed}, _} =
                     Task.await(caller, 1000)

          :async ->
            assert_receive {^caller, {:error, %Finch.Error{reason: :connection_closed}}}
        end

        assert Process.alive?(pool)
        assert_unregistered()
        {_state, data} = :sys.get_state(pool)
        assert data.requests == %{} && data.refs == %{} && data.requests_by_pid == %{}
      end
    end

    for kind <- [:sync, :async] do
      test "GOAWAY during #{kind} body transmission returns an error without killing the pool", %{
        request: req
      } do
        {:ok, pool} =
          start_server_and_connect_with([server_settings: [initial_window_size: 0]], fn port ->
            start_pool(port)
          end)

        req = %{req | body: "blocked body"}

        caller =
          case unquote(kind) do
            :sync -> Task.async(fn -> request(pool, req, []) end)
            :async -> Pool.async_request(pool, req, nil, [])
          end

        assert_recv_frames([headers()])

        server_send_frames([
          goaway(last_stream_id: 0, error_code: :enhance_your_calm, debug_data: "local rejection")
        ])

        case unquote(kind) do
          :sync ->
            assert {:error, %Finch.HTTPError{reason: :unprocessed}, _} = Task.await(caller, 1000)

          :async ->
            assert_receive {^caller, {:error, %Finch.HTTPError{reason: :unprocessed}}}
        end

        assert Process.alive?(pool)
        assert_unregistered()
        {_state, data} = :sys.get_state(pool)
        assert data.requests == %{} && data.refs == %{} && data.requests_by_pid == %{}
      end
    end
  end

  describe "requests" do
    test "request/response", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        result = request(pool, req, [])
        send(us, {:resp, result})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "hello to you", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "hello to you"}}}
    end

    test "keeps the pool alive when the server ends a response before upload completes", %{
      request: req
    } do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      request = %{
        req
        | method: "POST",
          body: {:stream, Stream.repeatedly(fn -> String.duplicate("x", 16_384) end)}
      }

      request_ref = Pool.async_request(pool, request, nil, [])

      # The initial HTTP/2 flow-control window permits only part of this
      # unbounded body, leaving the request's :send span active.
      assert [headers(stream_id: stream_id)] = recv_next_frames(1)

      assert_recv_frames([
        data(stream_id: ^stream_id),
        data(stream_id: ^stream_id),
        data(stream_id: ^stream_id),
        data(stream_id: ^stream_id)
      ])

      assert {_, %{requests: requests}} = :sys.get_state(pool)
      assert [%{telemetry: telemetry}] = Map.values(requests)
      refute Map.has_key?(telemetry, :recv)

      server_send_frames([
        headers(
          stream_id: stream_id,
          hbf: server_encode_headers([{":status", "413"}]),
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      assert_receive {^request_ref, {:status, 413}}
      assert_receive {^request_ref, {:headers, []}}
      assert_receive {^request_ref, :done}
      assert {_, %{requests: %{}}} = :sys.get_state(pool)
      assert Process.alive?(pool)
    end

    test "replies to a sync caller when the server ends a response before upload completes", %{
      request: req
    } do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      request = %{
        req
        | method: "POST",
          body: {:stream, Stream.repeatedly(fn -> String.duplicate("x", 16_384) end)}
      }

      spawn(fn -> send(us, {:resp, request(pool, request, [])}) end)

      # The flow-control window stops the upload part way, leaving the caller
      # blocked in its request call.
      assert [headers(stream_id: stream_id)] = recv_next_frames(1)

      assert_recv_frames([
        data(stream_id: ^stream_id),
        data(stream_id: ^stream_id),
        data(stream_id: ^stream_id),
        data(stream_id: ^stream_id)
      ])

      server_send_frames([
        headers(
          stream_id: stream_id,
          hbf: server_encode_headers([{":status", "413"}]),
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      assert_receive {:resp, {:ok, {413, [], ""}}}
      assert {_, %{requests: %{}}} = :sys.get_state(pool)
      assert Process.alive?(pool)
    end

    test "errors such as :max_header_list_size_reached are returned to the caller", %{
      request: req
    } do
      server_settings = [max_header_list_size: 5]

      {:ok, pool} =
        start_server_and_connect_with([server_settings: server_settings], fn port ->
          start_pool(port)
        end)

      assert {:error, error, _acc} = request(pool, %{req | headers: [{"foo", "bar"}]}, [])
      assert %{reason: {:max_header_list_size_exceeded, _, _}} = error
    end

    test "if server sends GOAWAY and then replies, we get the replies but are closed for writing",
         %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        result = request(pool, req, [])
        send(us, {:resp, result})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      # Force the connection to enter read only mode
      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "all good")
      ])

      :timer.sleep(10)

      # We can't send any more requests since the connection is closed for writing.
      assert {:error, %Finch.Error{reason: :read_only}, _acc} = request(pool, req, [])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "hello", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "hello"}}}

      # If the server now closes the socket, we actually shut down.
      :ok = :ssl.close(server_socket())

      Process.sleep(50)

      # If we try to make a request now that the server shut down, we get an error.
      assert {:error, %Finch.Error{reason: :disconnected}, _acc} = request(pool, req, [])
    end

    test "if server disconnects while there are waiting clients, we notify those clients", %{
      request: req
    } do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        result = request(pool, req, [])
        send(us, {:resp, result})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers]))
      ])

      :ok = :ssl.close(server_socket())

      assert_receive {:resp, {:error, %Finch.Error{reason: :connection_closed}, _acc}}
    end

    test "if connections reaches max concurrent streams, we return an error", %{request: req} do
      server_settings = [max_concurrent_streams: 1]

      {:ok, pool} =
        start_server_and_connect_with([server_settings: server_settings], fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        request(pool, req, [])
      end)

      assert_recv_frames([headers(stream_id: _stream_id)])

      assert {:error, %Finch.HTTPError{reason: :too_many_concurrent_requests}, _acc} =
               request(pool, req, [])
    end

    test "with wait_for_server_settings: true, request fails with :connection_not_ready until SETTINGS applied then succeeds",
         %{request: req} do
      us = self()

      server_opts = [
        assert_registered: false,
        defer_settings: true,
        server_settings: [max_concurrent_streams: 1]
      ]

      pool_opts = [wait_for_server_settings?: true]

      # Server defers sending SETTINGS so the client stays in :handshaking until we send them.
      {:ok, pool} =
        start_server_and_connect_with(server_opts, fn port ->
          start_pool(port, pool_opts)
        end)

      # First request: server has not sent SETTINGS yet, so we get only the error (no request is sent).
      assert {:error, %Finch.Error{reason: :connection_not_ready}, _acc} = request(pool, req, [])

      # Now send server SETTINGS; the client will receive and apply them.
      server_send_settings()

      # Second request must succeed.
      spawn(fn -> send(us, {:result, request(pool, req, [])}) end)
      assert_recv_frames([headers(stream_id: stream_id)])
      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "ok", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:result, {:ok, {200, [], "ok"}}}
    end

    test "ready? returns immediately when the pool is connected" do
      {:ok, pool} =
        start_server_and_connect_with(fn port -> start_pool(port) end)

      assert Pool.ready?(pool, 100)
    end

    test "ready? tolerates exited callers when the pool connects" do
      {:ok, pool} =
        start_server_and_connect_with(
          [assert_registered: false, defer_settings: true],
          fn port -> start_pool(port, wait_for_server_settings?: true) end
        )

      {caller, ref} = spawn_monitor(fn -> Pool.ready?(pool, :infinity) end)

      assert eventually(fn -> ready_waiter_count(pool) == 1 end)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}

      server_send_settings()
      assert_registered()
      assert ready_waiter_count(pool) == 0
      assert Pool.ready?(pool, 100)
    end

    test "ready? clears timed-out waiters when the pool connects" do
      {:ok, pool} =
        start_server_and_connect_with(
          [assert_registered: false, defer_settings: true],
          fn port -> start_pool(port, wait_for_server_settings?: true) end
        )

      monitors = Process.info(self(), :monitors)
      refute Pool.ready?(pool, 10)
      assert Process.info(self(), :monitors) == monitors

      server_send_settings()
      assert_registered()
      assert ready_waiter_count(pool) == 0
    end

    test "ready? retries dead pools without consuming unrelated monitor messages" do
      {pool, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^pool, :normal} = down
      send(self(), down)
      monitors = Process.info(self(), :monitors)

      assert :retry = Pool.ready?(pool, 100)
      assert_receive ^down
      assert Process.info(self(), :monitors) == monitors
    end

    test "ready? does not leave late replies in the caller mailbox" do
      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)
      :sys.suspend(pool)
      parent = self()

      task =
        Task.async(fn ->
          result = Pool.ready?(pool, 10)
          send(parent, :timed_out)

          receive do
            :inspect -> {result, Process.info(self(), :messages), Process.info(self(), :monitors)}
          end
        end)

      assert_receive :timed_out
      :sys.resume(pool)
      :sys.get_state(pool)
      send(task.pid, :inspect)

      assert {false, {:messages, []}, {:monitors, []}} = Task.await(task)
    end

    test "receive timeout with timeout of 0", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        resp = request(pool, req, receive_timeout: 0)
        send(us, {:resp, resp})
      end)

      assert_recv_frames([headers(stream_id: stream_id), rst_stream(stream_id: stream_id)])

      assert_receive {:resp, {:error, %Finch.Error{reason: :timeout}, _acc}}
    end

    test "receive timeout with timeout > 0", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        resp = request(pool, req, receive_timeout: 50)
        send(us, {:resp, resp})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers]))
      ])

      assert_receive {:resp, {:error, %Finch.Error{reason: :timeout}, _acc}}
    end

    test "request timeout with timeout > 0 that fires after request is done", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        resp = request(pool, req, receive_timeout: 50)
        send(us, {:resp, resp})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      server_send_frames([
        headers(
          stream_id: stream_id,
          hbf: server_encode_headers([{":status", "200"}]),
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      assert_receive {:resp, {:ok, _}}
      refute_receive _any, 200
    end

    test "receive timeout with timeout > 0 where :done arrives after timeout", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        resp = request(pool, req, receive_timeout: 10)
        send(us, {:resp, resp})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      # We sleep enough so that the timeout fires, then we send a response.
      Process.sleep(30)

      server_send_frames([
        headers(
          stream_id: stream_id,
          hbf: server_encode_headers([{":status", "200"}]),
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      # When there's a timeout, we cancel the request.
      assert_recv_frames([rst_stream(stream_id: ^stream_id, error_code: :cancel)])

      assert_receive {:resp, {:error, %Finch.Error{reason: :timeout}, _acc}}
    end

    test "receive timeout resets on each data chunk", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        resp = request(pool, req, receive_timeout: 100, request_timeout: :infinity)
        send(us, {:resp, resp})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers]))
      ])

      # Send 3 chunks spaced 50ms apart. Total ~150ms exceeds receive_timeout
      # of 100ms, but each chunk arrives within the window.
      for i <- 1..3 do
        Process.sleep(50)
        flags = if i == 3, do: set_flags(:data, [:end_stream]), else: 0x00
        server_send_frames([data(stream_id: stream_id, data: "chunk-#{i}", flags: flags)])
      end

      assert_receive {:resp, {:ok, _}}, 500
    end

    test "receive timeout resets when status and headers arrive", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        resp = request(pool, req, receive_timeout: 200, request_timeout: :infinity)
        send(us, {:resp, resp})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      # Each gap is within receive_timeout, but the response as a whole is not.
      Process.sleep(120)
      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers]))
      ])

      Process.sleep(120)

      server_send_frames([
        data(stream_id: stream_id, data: "ok", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "ok"}}}, 500
    end

    test "no request timers remain once a response completes", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        resp = request(pool, req, receive_timeout: 5_000, request_timeout: 5_000)
        send(us, {:resp, resp})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])
      hbf = server_encode_headers([{":status", "200"}])

      # Sent together so the pool handles them in one batch.
      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "ok", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "ok"}}}
      assert request_timers(pool) == []
    end

    test "request_timeout fires when total duration is exceeded", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        resp = request(pool, req, receive_timeout: 500, request_timeout: 100)
        send(us, {:resp, resp})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers]))
      ])

      # Chunks keep idle timeout alive but total time exceeds request_timeout
      for i <- 1..3 do
        Process.sleep(50)
        server_send_frames([data(stream_id: stream_id, data: "chunk-#{i}", flags: 0x00)])
      end

      assert_receive {:resp, {:error, %Finch.Error{reason: :timeout}, _acc}}, 500
    end
  end

  describe "async requests" do
    test "sends responses to the caller", %{test: finch_name} do
      {:ok, url} = start_server!()
      start_finch!(finch_name, url)

      request_ref =
        Finch.build(:get, url)
        |> Finch.async_request(finch_name)

      assert_receive {^request_ref, {:status, 200}}, 300
      assert_receive {^request_ref, {:headers, headers}} when is_list(headers)
      assert_receive {^request_ref, {:data, "Hello world!"}}
      assert_receive {^request_ref, :done}
    end

    test "sends errors to the caller", %{test: finch_name} do
      {:ok, url} = start_server!()
      start_finch!(finch_name, url)

      request_ref =
        Finch.build(:get, url <> "/wait/100")
        |> Finch.async_request(finch_name, receive_timeout: 10)

      assert_receive {^request_ref, {:error, %{reason: :timeout}}}, 300
    end

    test "canceled with cancel_async_request/1", %{test: finch_name} do
      {:ok, url} = start_server!()
      start_finch!(finch_name, url)

      ref =
        Finch.build(:get, url <> "/stream/1/50")
        |> Finch.async_request(finch_name)

      assert_receive {^ref, {:status, 200}}
      Finch.HTTP2.Pool.cancel_async_request(ref)
      refute_receive _
    end

    test "canceled if calling process exits normally", %{test: finch_name} do
      {:ok, url} = start_server!()
      start_finch!(finch_name, url)

      outer = self()

      caller =
        spawn(fn ->
          ref =
            Finch.build(:get, url <> "/stream/5/500")
            |> Finch.async_request(finch_name)

          send(outer, ref)

          # Stay alive long enough for the assertion to check the request is tracked
          receive do
            :continue -> :ok
          after
            500 -> :ok
          end
        end)

      assert_receive {Finch.HTTP2.Pool, {pool, _}} = ref

      assert {_, %{refs: %{^ref => _}}} = :sys.get_state(pool)

      # Let the spawned process exit normally
      send(caller, :continue)
      Process.sleep(100)
      refute Process.alive?(caller)

      assert {_, %{refs: refs}} = :sys.get_state(pool)
      assert refs == %{}
    end

    test "canceled if calling process exits abnormally", %{test: finch_name} do
      {:ok, url} = start_server!()
      start_finch!(finch_name, url)

      outer = self()

      caller =
        spawn(fn ->
          ref =
            Finch.build(:get, url <> "/stream/5/500")
            |> Finch.async_request(finch_name)

          send(outer, ref)

          # ensure process stays alive until explicitly exited
          Process.sleep(:infinity)
        end)

      assert_receive {Finch.HTTP2.Pool, {pool, _}} = ref

      assert {_, %{refs: %{^ref => _}}} = :sys.get_state(pool)

      Process.exit(caller, :shutdown)
      Process.sleep(100)
      refute Process.alive?(caller)

      assert {_, %{refs: refs}} = :sys.get_state(pool)
      assert refs == %{}
    end

    test "cancel_async_request/1 returns :ok when the pool is disconnected", %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      ref = Pool.async_request(pool, req, self(), [])

      # Force the connection to disconnect.
      :ok = :ssl.close(server_socket())
      Process.sleep(50)

      assert :ok = Pool.cancel_async_request(ref)
    end

    test "if server sends GOAWAY and then replies, we get the replies but are closed for writing",
         %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      ref = Pool.async_request(pool, req, nil, [])

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      # Force the connection to enter read only mode
      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "all good")
      ])

      :timer.sleep(10)

      # We can't send any more requests since the connection is closed for writing.
      ref2 = Pool.async_request(pool, req, nil, [])
      assert_receive {^ref2, {:error, %Finch.Error{reason: :read_only}}}

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "hello", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {^ref, {:status, 200}}
      assert_receive {^ref, {:headers, []}}
      assert_receive {^ref, {:data, "hello"}}

      # If the server now closes the socket, we actually shut down.
      :ok = :ssl.close(server_socket())

      Process.sleep(50)

      # If we try to make a request now that the server shut down, we get an error.
      ref3 = Pool.async_request(pool, req, nil, [])
      assert_receive {^ref3, {:error, %Finch.Error{reason: :disconnected}}}
    end

    test "if server disconnects while there are waiting clients, we notify those clients", %{
      request: req
    } do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      ref = Pool.async_request(pool, req, nil, [])

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers]))
      ])

      assert_receive {^ref, {:status, 200}}
      assert_receive {^ref, {:headers, []}}

      :ok = :ssl.close(server_socket())

      assert_receive {^ref, {:error, %Finch.Error{reason: :connection_closed}}}
    end

    test "errors such as :max_header_list_size_reached are returned to the caller", %{
      request: req
    } do
      server_settings = [max_header_list_size: 5]

      {:ok, pool} =
        start_server_and_connect_with([server_settings: server_settings], fn port ->
          start_pool(port)
        end)

      ref = Pool.async_request(pool, %{req | headers: [{"foo", "bar"}]}, nil, [])

      assert_receive {^ref, {:error, %{reason: {:max_header_list_size_exceeded, _, _}}}}
    end

    defp start_finch!(finch_name, url) do
      Finch.TestHelper.start_finch!(
        name: finch_name,
        pools: %{
          url => [
            protocols: [:http2],
            count: 5,
            conn_opts: [
              transport_opts: [
                verify: :verify_none
              ]
            ]
          ]
        }
      )
    end

    defp start_server! do
      {:ok, Application.get_env(:finch, :test_https_h2_url)}
    end
  end

  describe "ping_interval" do
    test "sends PING frames at the configured interval" do
      {:ok, _pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, ping_interval: 50)
        end)

      # Should receive a PING frame one interval after another
      assert_recv_frames([ping()])
      assert_recv_frames([ping()])
    end

    test "does not send PINGs when interval is :infinity" do
      {:ok, _pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, ping_interval: :infinity)
        end)

      # Wait a bit and verify no PING is received
      refute_receive {:ssl, _, _}, 100
    end

    test "responds to pong without error", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, ping_interval: 50)
        end)

      # Receive the PING and send a PONG back
      assert_recv_frames([ping(opaque_data: data)])
      server_send_frames([ping(stream_id: 0, flags: set_flags(:ping, [:ack]), opaque_data: data)])

      # Pool should still be functional - send a request
      spawn(fn ->
        {:ok, resp} = request(pool, req, [])
        send(us, {:resp, {:ok, resp}})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "ok", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "ok"}}}
    end
  end

  describe "idle ping reset" do
    test "ping timer resets on request activity", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, ping_interval: 50)
        end)

      # Send a request at 25ms, which should reset the ping timer
      Process.sleep(25)

      spawn(fn ->
        {:ok, resp} = request(pool, req, [])
        send(us, {:resp, {:ok, resp}})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "ok", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "ok"}}}

      # Record the time after the response was received
      activity_time = System.monotonic_time(:millisecond)

      # The PING should arrive >50ms after the last activity (the response).
      # If the timer hadn't been reset, it would have fired earlier (>50ms after connect).
      assert ping() = receive_ping_frame()

      ping_time = System.monotonic_time(:millisecond)
      elapsed = ping_time - activity_time

      # The PING should have arrived after at least ~100ms (allowing some slack from the 50ms interval)
      assert elapsed >= 50, "PING arrived too early (#{elapsed}ms), timer was not reset"
    end
  end

  describe "on-demand ping" do
    test "returns RTT on success" do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      spawn(fn ->
        result = Pool.ping(pool)
        send(us, {:ping_result, result})
      end)

      assert_recv_frames([ping(opaque_data: data)])

      server_send_frames([ping(stream_id: 0, flags: set_flags(:ping, [:ack]), opaque_data: data)])
      assert_receive {:ping_result, {:ok, rtt}}
      assert is_integer(rtt)
      assert rtt >= 0
    end

    test "returns error when disconnected" do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      # Close the server to force disconnection, and wait until the pool
      # handled it (it unregisters when it disconnects)
      :ok = :ssl.close(server_socket())
      assert_unregistered()

      assert {:error, %Finch.Error{reason: :disconnected}} = Pool.ping(pool)
    end

    test "returns error when read_only" do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      us = self()

      # Start a request to keep a pending stream
      spawn(fn ->
        result =
          request(
            pool,
            %{
              scheme: :https,
              method: "GET",
              path: "/",
              query: nil,
              host: "localhost",
              port: nil,
              headers: [],
              body: nil
            },
            []
          )

        send(us, {:resp, result})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      # Send GOAWAY to enter read_only state
      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      # The pool unregisters when it enters read_only state
      assert_unregistered()

      assert {:error, %Finch.Error{reason: :read_only}} = Pool.ping(pool)

      # Complete the pending request to clean up
      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "ok", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, _}}
    end

    test "pending pings fail on disconnect" do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      us = self()

      spawn(fn ->
        result = Pool.ping(pool)
        send(us, {:ping_result, result})
      end)

      # Wait for the PING frame to arrive
      assert_recv_frames([ping()])

      # Close server to force disconnect (don't send PONG)
      :ok = :ssl.close(server_socket())

      assert_receive {:ping_result, {:error, %Finch.Error{reason: :connection_closed}}}
    end
  end

  describe "connection draining" do
    test "expiry unregisters pool and stops it" do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, max_connection_age: 50, max_connection_age_jitter: 0)
        end)

      ref = Process.monitor(pool)
      assert [{^pool, _}] = Registry.lookup(:test, :pool_name)

      assert_receive {:unregister, _registry, _key, _pid}, 500
      assert [] = Registry.lookup(:test, :pool_name)

      assert_receive {:DOWN, ^ref, :process, ^pool, reason}, 1_000
      assert reason in [:normal, :noproc]
    end

    test "drain with in-flight requests completes them before stopping", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, max_connection_age: 200, max_connection_age_jitter: 0)
        end)

      ref = Process.monitor(pool)

      spawn(fn ->
        result = request(pool, req, [])
        send(us, {:resp, result})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      assert_receive {:unregister, _registry, _key, _pid}, 500

      # New requests should fail with :read_only
      assert {:error, %Finch.Error{reason: :read_only}, _acc} = request(pool, req, [])

      # Complete the in-flight request
      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "drained", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "drained"}}}

      assert_receive {:DOWN, ^ref, :process, ^pool, :normal}, 1_000
    end

    test "jitter does not crash" do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, max_connection_age: 50, max_connection_age_jitter: 50)
        end)

      ref = Process.monitor(pool)
      assert_receive {:DOWN, ^ref, :process, ^pool, reason}, 1_000
      assert reason in [:normal, :noproc]
    end
  end

  describe "caller monitoring" do
    test "a synchronous caller that exits mid-request has its stream cancelled", %{
      request: req
    } do
      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)

      caller = spawn(fn -> request(pool, req, receive_timeout: :infinity) end)

      assert_recv_frames([headers(stream_id: stream_id)])

      Process.exit(caller, :kill)

      assert_recv_frames([rst_stream(stream_id: ^stream_id, error_code: :cancel)])

      {:connected, data} = :sys.get_state(pool)
      assert data.requests == %{} && data.refs == %{} && data.requests_by_pid == %{}
    end

    test "GOAWAY after a synchronous caller exited does not leave the pool read-only", %{
      request: req
    } do
      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)

      caller = spawn(fn -> request(pool, req, receive_timeout: :infinity) end)

      assert_recv_frames([headers(stream_id: stream_id)])

      Process.exit(caller, :kill)

      assert_recv_frames([rst_stream(stream_id: ^stream_id, error_code: :cancel)])

      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      assert_unregistered()
      assert {:disconnected, _data} = :sys.get_state(pool)
      assert {:error, %Finch.Error{reason: :disconnected}, _acc} = request(pool, req, [])
    end

    test "callers are monitored once and demonitored when their last request ends", %{
      request: req
    } do
      us = self()

      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)

      ref1 = Pool.async_request(pool, req, nil, [])
      ref2 = Pool.async_request(pool, req, nil, [])

      assert_recv_frames([headers(stream_id: stream_id1), headers(stream_id: stream_id2)])

      assert monitor_count(pool, us) == 1

      server_send_frames([
        headers(
          stream_id: stream_id1,
          hbf: server_encode_headers([{":status", "200"}]),
          flags: set_flags(:headers, [:end_headers, :end_stream])
        ),
        headers(
          stream_id: stream_id2,
          hbf: server_encode_headers([{":status", "200"}]),
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      assert_receive {^ref1, :done}
      assert_receive {^ref2, :done}
      assert monitor_count(pool, us) == 0

      caller =
        spawn(fn ->
          send(us, {:resp, request(pool, req, [])})
          Process.sleep(:infinity)
        end)

      assert_recv_frames([headers(stream_id: stream_id3)])
      assert monitor_count(pool, caller) == 1

      server_send_frames([
        headers(
          stream_id: stream_id3,
          hbf: server_encode_headers([{":status", "200"}]),
          flags: set_flags(:headers, [:end_headers, :end_stream])
        )
      ])

      assert_receive {:resp, {:ok, {200, [], ""}}}
      assert monitor_count(pool, caller) == 0

      Process.exit(caller, :kill)
    end

    test "disconnecting drops the monitors of failed callers", %{request: req} do
      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)

      ref = Pool.async_request(pool, req, nil, [])

      assert_recv_frames([headers(stream_id: _stream_id)])
      assert monitor_count(pool, self()) == 1

      :ok = :ssl.close(server_socket())

      assert_receive {^ref, {:error, %Finch.Error{reason: :connection_closed}}}
      assert {:disconnected, _data} = :sys.get_state(pool)
      assert monitor_count(pool, self()) == 0
    end
  end

  describe "retries after :read_only" do
    test "a streamed body is not sent again", %{test: finch_name} do
      server_opts = [server_settings: [initial_window_size: 0]]

      url =
        start_server_and_connect_with([assert_registered: false] ++ server_opts, fn port ->
          url = "https://localhost:#{port}"
          conn_opts = [transport_opts: [verify: :verify_none]]
          pools = %{url => [protocols: [:http2], conn_opts: conn_opts]}
          start_supervised!({Finch, name: finch_name, pools: pools})
          url
        end)

      {:ok, device} = StringIO.open("blocked body")
      request = Finch.build(:post, url, [], {:stream, IO.binstream(device, 5)})
      caller = Task.async(fn -> Finch.request(request, finch_name) end)

      assert_recv_frames([headers(stream_id: stream_id)])

      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      assert {:error, %Finch.Error{reason: :connection_closed}} = Task.await(caller, 1000)
    end

    test "only a streamed body that can start over is reported as :read_only", %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with([server_settings: [initial_window_size: 0]], fn port ->
          start_pool(port)
        end)

      {:ok, device} = StringIO.open("blocked body")

      [list, file, other] =
        for stream <- [["blocked body"], File.stream!(__ENV__.file), IO.binstream(device, 5)] do
          Pool.async_request(pool, %{req | body: {:stream, stream}}, nil, [])
        end

      assert_recv_frames([headers(), headers(), headers(stream_id: stream_id)])

      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      assert_receive {^list, {:error, %Finch.Error{reason: :read_only}}}
      assert_receive {^file, {:error, %Finch.Error{reason: :read_only}}}
      assert_receive {^other, {:error, %Finch.Error{reason: :connection_closed}}}
    end
  end

  describe "leaving read-only state" do
    test "a synchronous caller that exits while read-only lets the pool disconnect", %{
      request: req
    } do
      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)

      caller = spawn(fn -> request(pool, req, receive_timeout: :infinity) end)

      assert_recv_frames([headers(stream_id: stream_id)])

      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      assert_unregistered()
      assert {:connected_read_only, _data} = :sys.get_state(pool)

      Process.exit(caller, :kill)

      assert eventually(fn -> match?({:disconnected, _}, :sys.get_state(pool)) end)
      assert {:error, %Finch.Error{reason: :disconnected}, _acc} = request(pool, req, [])
    end

    test "an async caller that exits while read-only lets the pool disconnect", %{
      request: req
    } do
      us = self()

      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)

      caller =
        spawn(fn ->
          send(us, {:ref, Pool.async_request(pool, req, nil, receive_timeout: :infinity)})
          Process.sleep(:infinity)
        end)

      assert_receive {:ref, _ref}
      assert_recv_frames([headers(stream_id: stream_id)])

      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      assert_unregistered()
      assert {:connected_read_only, _data} = :sys.get_state(pool)

      Process.exit(caller, :kill)

      assert eventually(fn -> match?({:disconnected, _}, :sys.get_state(pool)) end)
    end

    test "cancelling the last request while read-only lets the pool disconnect", %{
      request: req
    } do
      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)

      ref = Pool.async_request(pool, req, nil, receive_timeout: :infinity)

      assert_recv_frames([headers(stream_id: stream_id)])

      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      assert_unregistered()
      assert {:connected_read_only, _data} = :sys.get_state(pool)

      assert :ok = Pool.cancel_async_request(ref)
      assert {:disconnected, _data} = :sys.get_state(pool)
    end

    test "a draining pool stops once its only caller exits", %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, max_connection_age: 200, max_connection_age_jitter: 0)
        end)

      pool_ref = Process.monitor(pool)

      caller = spawn(fn -> request(pool, req, receive_timeout: :infinity) end)

      assert_recv_frames([headers(stream_id: _stream_id)])
      assert_receive {:unregister, _registry, _key, _pid}, 500
      assert {:connected_read_only, %{draining: true}} = :sys.get_state(pool)

      Process.exit(caller, :kill)

      assert_receive {:DOWN, ^pool_ref, :process, ^pool, :normal}, 1_000
    end

    test "a draining pool replies to the last cancel before stopping", %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port, max_connection_age: 200, max_connection_age_jitter: 0)
        end)

      pool_ref = Process.monitor(pool)

      ref = Pool.async_request(pool, req, nil, receive_timeout: :infinity)

      assert_recv_frames([headers(stream_id: _stream_id)])
      assert_receive {:unregister, _registry, _key, _pid}, 500
      assert {:connected_read_only, %{draining: true}} = :sys.get_state(pool)

      assert :ok = Pool.cancel_async_request(ref)
      assert_receive {:DOWN, ^pool_ref, :process, ^pool, :normal}, 1_000
    end

    test "GOAWAY during the only upload lets the pool disconnect", %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with([server_settings: [initial_window_size: 0]], fn port ->
          start_pool(port)
        end)

      req = %{req | body: "blocked body"}
      ref = Pool.async_request(pool, req, nil, receive_timeout: :infinity)

      assert_recv_frames([headers(stream_id: stream_id)])

      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      assert_receive {^ref, {:error, %Finch.Error{reason: :read_only}}}
      assert {:disconnected, _data} = :sys.get_state(pool)
    end

    test "a draining pool stops when its only request is an upload", %{request: req} do
      {:ok, pool} =
        start_server_and_connect_with([server_settings: [initial_window_size: 0]], fn port ->
          start_pool(port, max_connection_age: 200, max_connection_age_jitter: 0)
        end)

      pool_ref = Process.monitor(pool)

      req = %{req | body: "blocked body"}
      ref = Pool.async_request(pool, req, nil, receive_timeout: :infinity)

      assert_recv_frames([headers(stream_id: _stream_id)])
      assert_receive {^ref, {:error, %Finch.Error{reason: :read_only}}}, 500
      assert_receive {:DOWN, ^pool_ref, :process, ^pool, :normal}, 1_000
    end
  end

  describe "pool registration" do
    test "GOAWAY causes pool to unregister from the registry", %{request: req} do
      us = self()

      {:ok, pool} = start_server_and_connect_with(fn port -> start_pool(port) end)

      # Pool should be registered after connecting
      assert [{^pool, _}] = Registry.lookup(:test, :pool_name)

      spawn(fn ->
        result = request(pool, req, [])
        send(us, {:resp, result})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      # Send GOAWAY to enter read_only mode
      server_send_frames([
        goaway(last_stream_id: stream_id, error_code: :no_error, debug_data: "bye")
      ])

      assert_unregistered()

      # Complete the pending request
      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "ok", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "ok"}}}

      assert_unregistered()
    end

    test "disconnect unregisters and reconnect re-registers", %{request: req} do
      us = self()

      {:ok, pool} =
        start_server_and_connect_with(fn port ->
          start_pool(port)
        end)

      # Pool should be registered after connecting
      assert [{^pool, _}] = Registry.lookup(:test, :pool_name)

      # Close the server socket to force disconnection
      :ok = :ssl.close(server_socket())
      assert_unregistered()

      # Accept a new connection on the same listen socket (pool will reconnect)
      server = Process.get(@pdict_key)
      server = MockHTTP2Server.accept_socket(server)
      Process.put(@pdict_key, server)

      assert_registered()

      # Pool should be re-registered after reconnecting
      assert [{^pool, _}] = Registry.lookup(:test, :pool_name)

      # Verify pool is functional by sending a request
      spawn(fn ->
        result = request(pool, req, [])
        send(us, {:resp, result})
      end)

      assert_recv_frames([headers(stream_id: stream_id)])

      hbf = server_encode_headers([{":status", "200"}])

      server_send_frames([
        headers(stream_id: stream_id, hbf: hbf, flags: set_flags(:headers, [:end_headers])),
        data(stream_id: stream_id, data: "hello", flags: set_flags(:data, [:end_stream]))
      ])

      assert_receive {:resp, {:ok, {200, [], "hello"}}}
    end
  end

  defp request(pool, req, opts) do
    acc = {nil, [], ""}

    fun = fn
      {:status, value}, {_, headers, body} -> {:cont, {value, headers, body}}
      {:headers, value}, {status, headers, body} -> {:cont, {status, headers ++ value, body}}
      {:data, value}, {status, headers, body} -> {:cont, {status, headers, body <> value}}
    end

    Pool.request(pool, req, acc, fun, nil, opts)
  end

  defp request_timers(pool) do
    {:status, _pid, _mod, [_pdict, _sys_state, _parent, _debug, status]} = :sys.get_status(pool)

    for {:data, items} <- status,
        {~c"Time-outs", {_count, timers}} <- items,
        {{:timeout, {name, _ref}}, _content} <- timers,
        name in [:receive_timeout, :request_timeout],
        do: name
  end

  defp monitor_count(pool, pid) do
    {:monitors, monitors} = Process.info(pool, :monitors)
    Enum.count(monitors, &(&1 == {:process, pid}))
  end

  defp ready_waiter_count(pool) do
    {_state, data} = :sys.get_state(pool)
    length(data.awaiting_ready)
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(1)
      eventually(fun, attempts - 1)
    end
  end

  defp start_server_and_connect_with(opts \\ [], fun) do
    {result, server} = MockHTTP2Server.start_and_connect_with(opts, fun)

    if false != opts[:assert_registered] do
      assert_registered()
    end

    Process.put(@pdict_key, server)

    result
  end

  def assert_registered() do
    assert_receive({:register, _registry, _key, _pid, _})
    assert [{_, _} | _] = Registry.lookup(:test, :pool_name)
  end

  defp assert_unregistered() do
    assert_receive {:unregister, _registry, _key, _pid}
    assert [] = Registry.lookup(:test, :pool_name)
  end

  defp recv_next_frames(n) do
    server = Process.get(@pdict_key)
    MockHTTP2Server.recv_next_frames(server, n)
  end

  defp server_encode_headers(headers) do
    server = Process.get(@pdict_key)
    {server, hbf} = MockHTTP2Server.encode_headers(server, headers)
    Process.put(@pdict_key, server)
    hbf
  end

  defp server_send_frames(frames) do
    server = Process.get(@pdict_key)
    :ok = MockHTTP2Server.send_frames(server, frames)
  end

  defp server_socket() do
    server = Process.get(@pdict_key)
    MockHTTP2Server.get_socket(server)
  end

  defp server_send_settings() do
    server = Process.get(@pdict_key)
    :ok = MockHTTP2Server.send_server_settings(server)
  end

  # Receive frames from server socket, skipping non-PING frames (e.g. WINDOW_UPDATE).
  # Returns the first PING frame found.
  defp receive_ping_frame do
    server = Process.get(@pdict_key)
    receive_ping_frame(server, "")
  end

  defp receive_ping_frame(%{socket: server_socket} = server, buffer) do
    data =
      case buffer do
        "" ->
          assert_receive {:ssl, ^server_socket, data}, 500
          data

        _ ->
          buffer
      end

    case Mint.HTTP2.Frame.decode_next(data) do
      {:ok, ping(opaque_data: _) = frame, _rest} ->
        frame

      {:ok, _other_frame, rest} ->
        receive_ping_frame(server, rest)

      :more ->
        assert_receive {:ssl, ^server_socket, more_data}, 500
        receive_ping_frame(server, data <> more_data)
    end
  end

  defp listener(us) do
    receive do
      msg ->
        send(us, msg)
        listener(us)
    end
  end
end
