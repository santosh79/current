defmodule Current.Consensus.Supervisor do
  @moduledoc """
  Supervises the live activity consumers of consensus:

      ActivityHub -> ActivityLog

  RuntimeSupervisor owns Log, SingleNodeServer and EventStore, in that
  startup order. Replacing any of them rebuilds the runtime and all its
  subscriptions. `:rest_for_one` here restarts ActivityLog when its hub
  is replaced, so it subscribes to the new hub.
  """

  use Supervisor

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {Current.ActivityHub, consensus: Current.Consensus.SingleNodeServer},
      # A subscriber of the hub, so it sits after the hub: whenever the hub
      # is replaced this restarts and subscribes again.
      Current.ActivityLog
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
