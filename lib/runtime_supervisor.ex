defmodule Current.RuntimeSupervisor do
  @moduledoc """
  Supervises one complete incarnation of the Current runtime.

  The consensus WAL is the runtime's durable authority. It starts first
  and replays synchronously before any other runtime component starts.

  If the WAL, consensus server, EventStore, failed-event projection or event
  registry terminates, this supervisor shuts down the entire runtime. Its
  parent, Current.Supervisor, may then start a fresh incarnation, reopening
  and replaying the WAL. In particular, replacing consensus also replaces
  its subscribers, so EventStore cannot retain a stale subscription.
  """

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(
      __MODULE__,
      opts,
      name: __MODULE__
    )
  end

  @impl true
  def init(_opts) do
    config = Application.get_env(:current, :http, [])

    children =
      [
        Supervisor.child_spec(
          Current.Consensus.Log,
          restart: :temporary,
          significant: true
        ),
        Supervisor.child_spec(
          Current.Consensus.FailedEventsLog,
          restart: :temporary,
          significant: true
        ),
        Supervisor.child_spec(
          {Registry, keys: :duplicate, name: Current.EventRegistry},
          restart: :temporary,
          significant: true
        ),
        Supervisor.child_spec(
          {Current.Consensus.SingleNodeServer,
           name: Current.Consensus.SingleNodeServer, log: Current.Consensus.Log},
          restart: :temporary,
          significant: true
        ),
        Supervisor.child_spec(
          Current.EventStore,
          restart: :temporary,
          significant: true
        ),
        Current.Consensus.Supervisor,
        Current.TaskStore,
        Current.ProposalStore,
        Current.WorkflowStore
      ] ++
        proposal_files_children() ++
        [
          {
            DynamicSupervisor,
            name: Current.WorkflowSupervisor, strategy: :one_for_one
          },
          Current.ModelCatalog,
          Current.TaskDispatcher
        ]

    children =
      case Keyword.get(config, :enabled, true) do
        true -> children ++ Current.HTTP.Server.children()
        _ -> children
      end

    Supervisor.init(
      children,
      strategy: :one_for_one,
      auto_shutdown: :any_significant
    )
  end

  defp proposal_files_children do
    if Application.get_env(:current, :generate_proposal_files, false) do
      [
        Supervisor.child_spec(
          Current.ProposalFiles.Supervisor,
          restart: :temporary,
          significant: false
        )
      ]
    else
      []
    end
  end
end
