# HTTP servers of tests ask the operating system for a free port (port 0), so two of them
# never want the same one.
defmodule Skein.Runtime.TestPorts do
  @doc """
  Starts a Bandit server bound to an OS-assigned port on 127.0.0.1 and
  returns `{pid, port}`. Any `:port`/`:ip`/`:startup_log` in `opts` is
  overridden.
  """
  def start_bandit!(opts) do
    {:ok, pid} =
      opts
      |> Keyword.merge(port: 0, ip: {127, 0, 0, 1}, startup_log: false)
      |> Bandit.start_link()

    {pid, bandit_port(pid)}
  end

  @doc """
  Reads the OS-assigned port back from a running Bandit server (Bandit
  returns the ThousandIsland supervisor pid).
  """
  def bandit_port(bandit_pid) do
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit_pid)
    port
  end

  @doc """
  Reads the OS-assigned port back from a `Skein.Runtime.Server` started
  with `port: 0`.
  """
  def server_port(server) do
    %{bandit_pid: bandit_pid} = :sys.get_state(server)
    bandit_port(bandit_pid)
  end
end

Code.require_file("support/llm_backends.ex", __DIR__)
Code.require_file("support/scripted_server.ex", __DIR__)

# A message that a test waits for takes longer than the default 100 ms on a busy machine.
ExUnit.start(assert_receive_timeout: 5_000)
