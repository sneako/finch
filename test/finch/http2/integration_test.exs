defmodule Finch.HTTP2.IntegrationTest do
  use ExUnit.Case, async: false

  alias Finch.MockHTTP2Server
  alias Finch.TestHelper

  @moduletag :capture_log

  setup_all do
    {:ok, url: Application.get_env(:finch, :test_https_h2_url)}
  end

  test "sends http2 requests", %{url: url} do
    TestHelper.start_finch!(
      name: TestFinch,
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

    assert {:ok, response} = Finch.build(:get, url) |> Finch.request(TestFinch)
    assert response.body == "Hello world!"
  end

  test "sends the first request through a dynamically started pool", %{url: url} do
    start_supervised!(
      {Finch,
       name: TestFinch,
       pools: %{
         default: [
           protocols: [:http2],
           conn_opts: [transport_opts: [verify: :verify_none]]
         ]
       }}
    )

    assert {:ok, response} = Finch.build(:get, url) |> Finch.request(TestFinch)
    assert response.body == "Hello world!"
  end

  test "sends concurrent first requests through a dynamically started pool", %{url: url} do
    start_supervised!(
      {Finch,
       name: TestFinch,
       pools: %{
         default: [
           protocols: [:http2],
           conn_opts: [transport_opts: [verify: :verify_none]]
         ]
       }}
    )

    results =
      Task.async_stream(
        1..10,
        fn _ -> Finch.build(:get, url) |> Finch.request(TestFinch) end,
        max_concurrency: 10
      )
      |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, {:ok, %Finch.Response{status: 200}}}, &1))
  end

  test "releases all callers when a dynamically started pool receives server settings" do
    start_finch_waiting_for_server_settings!()

    {request_tasks, server} =
      MockHTTP2Server.start_and_connect_with([defer_settings: true], fn port ->
        pool = Finch.Pool.new("https://localhost:#{port}")

        Enum.map(1..10, fn _ ->
          Task.async(fn ->
            Finch.Pool.Manager.get_pool(TestFinch, pool, pool_timeout: 1_000)
          end)
        end)
      end)

    Enum.each(request_tasks, fn task -> refute Task.yield(task, 20) end)
    :ok = MockHTTP2Server.send_server_settings(server)

    Enum.each(request_tasks, fn task ->
      assert {pool, Finch.HTTP2.Pool} = Task.await(task, 1_000)
      assert is_pid(pool)
    end)
  end

  test "times out waiting for a dynamically started pool" do
    start_finch_waiting_for_server_settings!()

    {request_task, _server} =
      MockHTTP2Server.start_and_connect_with([defer_settings: true], fn port ->
        request = Finch.build(:get, "https://localhost:#{port}")

        Task.async(fn ->
          started = System.monotonic_time(:millisecond)
          result = Finch.request(request, TestFinch, pool_timeout: 50)
          elapsed = System.monotonic_time(:millisecond) - started
          {result, elapsed}
        end)
      end)

    assert {{:error, %Finch.Error{reason: :pool_not_available}}, elapsed} =
             Task.await(request_task, 1_000)

    assert elapsed >= 40
  end

  for timeout <- [1_000, :infinity] do
    test "waits for a replacement pool with pool_timeout #{inspect(timeout)}" do
      start_finch_waiting_for_server_settings!()

      {{task, pool}, server} =
        MockHTTP2Server.start_and_connect_with([defer_settings: true], fn port ->
          pool = Finch.Pool.new("https://localhost:#{port}")

          task =
            Task.async(fn ->
              Finch.Pool.Manager.get_pool(TestFinch, pool, pool_timeout: unquote(timeout))
            end)

          {task, pool}
        end)

      old_pool = waiting_pool(pool)
      Process.exit(old_pool, :kill)
      _server = MockHTTP2Server.accept_socket(server)

      assert {new_pool, Finch.HTTP2.Pool} = Task.await(task, 500)
      assert new_pool != old_pool
    end
  end

  test "pool restarts do not reset the readiness timeout" do
    start_finch_waiting_for_server_settings!()

    {{task, pool}, _server} =
      MockHTTP2Server.start_and_connect_with([defer_settings: true], fn port ->
        pool = Finch.Pool.new("https://localhost:#{port}")

        task =
          Task.async(fn ->
            Finch.Pool.Manager.get_pool(TestFinch, pool, pool_timeout: 1_000)
          end)

        {task, pool}
      end)

    old_pool = waiting_pool(pool)
    refute Task.yield(task, 750)
    Process.exit(old_pool, :kill)

    # Leave the replacement waiting for its handshake. Only the time remaining
    # from the original timeout should be available to it.
    assert :not_ready = Task.await(task, 500)
  end

  test "sends the query string", %{url: url} do
    TestHelper.start_finch!(
      name: TestFinch,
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

    query_string = URI.encode_query(test: true, these: "params")
    url = url <> "/query?" <> query_string

    assert {:ok, response} = Finch.build(:get, url) |> Finch.request(TestFinch)
    assert response.body == query_string
  end

  test "multiplexes requests over a single pool", %{url: url} do
    TestHelper.start_finch!(
      name: TestFinch,
      pools: %{
        url => [
          protocols: [:http2],
          count: 1,
          conn_opts: [
            transport_opts: [
              verify: :verify_none
            ]
          ]
        ]
      }
    )

    # We create multiple requests here using a single connection. There is a delay
    # in the response. But because we allow each request to run simultaneously
    # they shouldn't block each other which we check with a rough time estimates
    request = Finch.build(:get, url <> "/wait/1000")

    results =
      1..50
      |> Enum.map(fn _ ->
        Task.async(fn ->
          start = System.monotonic_time()
          {:ok, _} = Finch.request(request, TestFinch)
          System.monotonic_time() - start
        end)
      end)
      |> Enum.map(&Task.await/1)

    for result <- results do
      time = System.convert_time_unit(result, :native, :millisecond)
      assert time <= 1200
    end
  end

  @tag skip: TestHelper.ssl_version() < [10, 2]
  test "writes TLS secrets to SSLKEYLOGFILE file", %{url: url} do
    tmp_dir = System.tmp_dir()
    log_file = Path.join(tmp_dir, "ssl-key-file.log")
    :ok = System.put_env("SSLKEYLOGFILE", log_file)

    TestHelper.start_finch!(
      name: TestFinch,
      pools: %{
        url => [
          protocols: [:http2],
          count: 5,
          conn_opts: [
            transport_opts: [
              verify: :verify_none,
              keep_secrets: true,
              versions: [:"tlsv1.2", :"tlsv1.3"]
            ]
          ]
        ]
      }
    )

    try do
      assert {:ok, response} = Finch.build(:get, url) |> Finch.request(TestFinch)
      assert response.body == "Hello world!"
      assert File.stat!(log_file).size > 0
    after
      File.rm!(log_file)
      System.delete_env("SSLKEYLOGFILE")
    end
  end

  test "cancel streaming response", %{url: url} do
    TestHelper.start_finch!(
      name: TestFinch,
      pools: %{
        url => [
          protocols: [:http2],
          conn_opts: [
            transport_opts: [
              verify: :verify_none
            ]
          ]
        ]
      }
    )

    assert catch_throw(
             Finch.stream(
               Finch.build(:get, url <> "/stream/1/500"),
               TestFinch,
               :ok,
               fn {:status, _}, :ok ->
                 throw(:error)
               end
             )
           ) == :error

    refute_receive _
  end

  test "cancel completed streaming response", %{url: url} do
    TestHelper.start_finch!(
      name: TestFinch,
      pools: %{
        url => [
          protocols: [:http2],
          conn_opts: [
            transport_opts: [
              verify: :verify_none
            ]
          ]
        ]
      }
    )

    assert catch_throw(
             Finch.stream(
               Finch.build(:get, url),
               TestFinch,
               :ok,
               fn
                 {:data, _}, :ok -> throw(:error)
                 _, :ok -> :ok
               end
             )
           ) == :error

    refute_receive _
  end

  test "connects through the proxy in conn_opts", %{url: url} do
    {:ok, proxy} = :gen_tcp.listen(0, mode: :binary, active: false)
    {:ok, proxy_port} = :inet.port(proxy)

    start_supervised!(
      {Finch,
       name: TestFinch,
       pools: %{
         url => [
           protocols: [:http2],
           conn_opts: [proxy: {:http, "localhost", proxy_port, []}]
         ]
       }}
    )

    assert {:ok, socket} = :gen_tcp.accept(proxy, 1_000)
    assert {:ok, "CONNECT " <> _} = :gen_tcp.recv(socket, 0, 1_000)
    :ok = :gen_tcp.close(socket)
    stop_supervised!(TestFinch)
  end

  test "does not proxy plain HTTP" do
    {:ok, proxy} = :gen_tcp.listen(0, [])
    {:ok, proxy_port} = :inet.port(proxy)
    parent = self()

    :telemetry.attach(
      "plain-http-proxy",
      [:finch, :connect, :stop],
      fn _event, _measurements, meta, _config -> send(parent, meta) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("plain-http-proxy") end)

    start_supervised!(
      {Finch,
       name: TestFinch,
       pools: %{
         "http://localhost:#{proxy_port}" => [
           protocols: [:http2],
           conn_opts: [proxy: {:http, "localhost", proxy_port, []}]
         ]
       }}
    )

    assert_receive %{error: %Finch.Error{reason: :plain_http_proxying_unsupported} = error}, 1_000
    assert Exception.message(error) == "proxying plain HTTP is not supported on HTTP/2 pools"
    assert {:error, :timeout} = :gen_tcp.accept(proxy, 0)
  end

  defp waiting_pool(pool) do
    {supervisor, _, _, _} = Finch.Pool.Manager.get_pool_supervisor(TestFinch, pool)
    [{_, pid, _, _}] = Supervisor.which_children(supervisor)

    assert eventually(fn ->
             {_, data} = :sys.get_state(pid)
             length(data.awaiting_ready) == 1
           end)

    pid
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(5)
      eventually(fun, attempts - 1)
    end
  end

  defp start_finch_waiting_for_server_settings! do
    start_supervised!(
      {Finch,
       name: TestFinch,
       pools: %{
         default: [
           protocols: [:http2],
           conn_opts: [transport_opts: [verify: :verify_none]],
           http2: [wait_for_server_settings?: true]
         ]
       }}
    )
  end
end
