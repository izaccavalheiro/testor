defmodule Testor.Scripts do
  @moduledoc """
  The scripts a machine needs to be an agent, served by testor so that joining needs nothing but
  its address (`runner/agent-install.ps1`, docs/jobs.md "Agents on other machines"): `run.ps1`,
  `agent.ps1`, `device.ps1`, `agent-install.ps1`, and on Windows `sysinfo.ps1`.

  A release carries them in `priv/runner` (mix.exs copies them from `runner/` when it builds);
  from the sources, they are read from `runner/`. Agents compare the manifest's hashes with
  their own copies to update themselves (`"autoUpdate": true` in agent.json).
  """

  @names ~w(run.ps1 agent.ps1 device.ps1 agent-install.ps1)
  @source Path.expand("../../../runner", __DIR__)

  @doc "Where the scripts are read from."
  def dir, do: Enum.find([Application.app_dir(:testor, "priv/runner"), @source], @source, &File.dir?/1)

  @doc "A script's path, or nil for a name that is not one of them or a file that is missing."
  def path("sysinfo.ps1"), do: existing(Application.app_dir(:testor, "priv/sysinfo.ps1"))
  def path(name) when name in @names, do: existing(Path.join(dir(), name))
  def path(_name), do: nil

  @doc ~S(Every script there is: `%{name => %{"sha256", "bytes"}}`.)
  def manifest do
    for name <- ["sysinfo.ps1" | @names], file = path(name), into: %{} do
      data = File.read!(file)

      {name,
       %{"sha256" => :crypto.hash(:sha256, data) |> Base.encode16(case: :lower), "bytes" => byte_size(data)}}
    end
  end

  defp existing(path), do: if(File.regular?(path), do: path)
end
