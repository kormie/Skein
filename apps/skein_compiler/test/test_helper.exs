# Load skein_runtime beam files for integration tests that need runtime modules.
# We can't add it as a mix dep (circular: runtime depends on compiler).
umbrella_build = Path.expand("../../../_build/#{Mix.env()}/lib", __DIR__)

if File.dir?(umbrella_build) do
  umbrella_build
  |> File.ls!()
  |> Enum.each(fn lib ->
    ebin = Path.join([umbrella_build, lib, "ebin"])
    if File.dir?(ebin), do: Code.prepend_path(String.to_charlist(ebin))
  end)

  # Ensure key runtime applications are loaded (not started) so their
  # config is available for integration tests
  # Add OTP application ebin paths needed by runtime integration tests
  for otp_app <- [:crypto, :asn1, :public_key, :ssl] do
    case :code.lib_dir(otp_app, :ebin) do
      {:error, _} ->
        # Try to find it from Erlang's root
        otp_root = :code.root_dir()
        lib_dir = Path.join([to_string(otp_root), "lib"])

        if File.dir?(lib_dir) do
          lib_dir
          |> File.ls!()
          |> Enum.filter(&String.starts_with?(&1, to_string(otp_app)))
          |> Enum.each(fn dir ->
            ebin = Path.join([lib_dir, dir, "ebin"])
            if File.dir?(ebin), do: :code.add_pathz(String.to_charlist(ebin))
          end)
        end

      path ->
        :code.add_pathz(path)
    end
  end

  for app <- [
        :crypto,
        :asn1,
        :public_key,
        :ssl,
        :telemetry
      ] do
    Application.ensure_all_started(app)
  end

  for app <- [:plug, :bandit, :thousand_island, :telemetry, :mime, :hpax, :websock, :plug_crypto] do
    Application.load(app)
  end
end

defmodule Skein.TestPrograms do
  @moduledoc false

  @doc """
  Unloads every compiled Skein program.

  A variant whose type is not known is looked up in all the programs that are
  loaded. In a test that must be the program of the test, and not what an
  earlier test left behind.
  """
  def unload do
    for {module, _file} <- :code.all_loaded(),
        String.starts_with?(Atom.to_string(module), ["Elixir.Skein.User.", "Elixir.Skein.Agent."]) do
      :code.purge(module)
      :code.delete(module)
    end

    :ok
  end

  @doc """
  Empties a server of the runtime, such as `Skein.Runtime.Timer`, after a test.

  The runtime is not started as an application here. So the first test that needs the
  server starts it, and the server ends with that test. By now it may be gone.
  """
  def reset(server) do
    server.reset_all()
  catch
    :exit, _gone -> :ok
  end
end

ExUnit.start()
