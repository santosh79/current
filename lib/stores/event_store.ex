defmodule Current.EventStore do
  @moduledoc """
  The canonical, validated projection of every event that has gone
  through consensus.

  Current.EventStore itself has no disk backing -- Current.Consensus.Log
  is the durable authority. So on every start (including the runtime
  rebuild that follows a Log crash, and a full application restart),
  EventStore reconstructs its state by replaying the entire durable
  commit history from Log through the same transition-validating logic
  used for live consensus notifications. Entry positions are consensus commit
  indexes, with gaps for rejected events. Because validation is a pure function of "the
  events already accepted for this workflow_id, in order," replaying the
  whole history in commit order reproduces exactly the same
  accepted/rejected outcome for every event as happened originally --
  including which events land in Current.Consensus.FailedEventsLog,
  which is rebuilt as a side effect of that same replay rather than
  needing any durability of its own.
  """

  use GenServer

  require Logger

  alias Current.Consensus.{Commit, FailedEventsLog, Log, SingleNodeServer}
  alias Current.EventStore.Entry
  alias Current.WorkflowReducer

  @entries_table Current.EventStore.Entries
  @workflow_index Current.EventStore.WorkflowIndex

  @type state :: %{
          last_applied_index: non_neg_integer()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    @entries_table =
      :ets.new(@entries_table, [:named_table, :ordered_set, :protected, read_concurrency: true])

    @workflow_index =
      :ets.new(@workflow_index, [:named_table, :bag, :protected, read_concurrency: true])

    # Subscribe before taking the snapshot: commits ordered during replay are
    # either in the snapshot or queued in our mailbox (possibly both).
    :ok = SingleNodeServer.subscribe(SingleNodeServer, self())
    state = %{last_applied_index: 0}

    {:ok, rebuild_from_log(state)}
  end

  # ---------------------------------------------------------------------------
  # Queries
  # ---------------------------------------------------------------------------

  @doc """
  All events for a workflow stream, oldest first.
  """
  @spec list_by_workflow_id(Current.Id.t()) :: [Current.Event.t()]
  def list_by_workflow_id(workflow_id) do
    workflow_id
    |> list_entries_by_workflow_id()
    |> Enum.map(& &1.event)
  end

  @doc """
  All entries for a workflow stream -- events with their log positions --
  oldest first.
  """
  @spec list_entries_by_workflow_id(Current.Id.t()) :: [Entry.t()]
  def list_entries_by_workflow_id(workflow_id) do
    @workflow_index
    |> :ets.lookup(workflow_id)
    |> Enum.map(fn {^workflow_id, position} -> position end)
    |> Enum.sort()
    |> Enum.map(&entry_at!/1)
  end

  @doc """
  Returns the complete event log in insertion order, oldest first.
  """
  @spec complete_log_entries() :: {:ok, [Entry.t()]}
  def complete_log_entries do
    entries =
      @entries_table
      |> :ets.tab2list()
      |> Enum.map(fn {_position, entry} -> entry end)

    {:ok, entries}
  end

  @doc """
  Returns committed entries strictly after `position`, in commit order.
  """
  @spec entries_after(non_neg_integer(), pos_integer()) ::
          {:ok, [Entry.t()]}
  def entries_after(position, limit \\ 100)
      when is_integer(position) and
             position >= 0 and
             is_integer(limit) and
             limit > 0 do
    {:ok, take_entries_after(position, limit)}
  end

  @doc """
  Returns the consensus index of the most recently accepted entry.
  Returns 0 when no event has been accepted. Rejected commits leave gaps;
  this is not necessarily the WAL head or the last applied commit index.
  """
  @spec latest_position() :: non_neg_integer()
  def latest_position do
    case :ets.last(@entries_table) do
      :"$end_of_table" -> 0
      position -> position
    end
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def handle_info({:consensus_confirmed, %Commit{} = commit}, state) do
    {:noreply, apply_commit(state, commit, true)}
  end

  # ---------------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------------

  defp rebuild_from_log(state) do
    Enum.reduce(Log.complete_log(), state, fn commit, acc ->
      apply_commit(acc, commit, false)
    end)
  end

  defp apply_commit(state, %Commit{index: index}, _notify?)
       when index <= state.last_applied_index,
       do: state

  defp apply_commit(state, %Commit{index: index, events: events}, notify?) do
    if index != state.last_applied_index + 1 do
      raise "EventStore expected commit #{state.last_applied_index + 1}, got #{index}"
    end

    case events do
      [event] ->
        event = Current.Event.Schema.upcast(event)

        case validate_workflow_transition(event) do
          :ok ->
            entry = %Entry{
              position: index,
              event: event,
              inserted_at: DateTime.utc_now()
            }

            true = :ets.insert(@entries_table, {index, entry})
            maybe_index_workflow(event, index)
            if notify?, do: Current.EventNotifier.notify(entry)

          {:error, reason} ->
            :ok = FailedEventsLog.put(index, event, reason)

            if notify? do
              Logger.warning(fn ->
                "EventStore rejected live consensus commit #{index} " <>
                  "(#{inspect(event.__struct__)}): " <>
                  inspect(reason, limit: 20, printable_limit: 500)
              end)
            end
        end

      [] ->
        # Historical empty commits still advance the applied cursor.
        :ok

      _ ->
        raise "EventStore cannot replay multi-event commit #{index}; " <>
                "migrate this WAL before upgrading to one event per commit"
    end

    %{state | last_applied_index: index}
  end

  defp validate_workflow_transition(event) do
    case Map.get(event, :workflow_id) do
      nil ->
        :ok

      workflow_id ->
        existing_events = list_by_workflow_id(workflow_id)

        case WorkflowReducer.replay(existing_events ++ [event]) do
          {:ok, _workflow} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp maybe_index_workflow(event, position) do
    case Map.get(event, :workflow_id) do
      nil ->
        :ok

      workflow_id ->
        true = :ets.insert(@workflow_index, {workflow_id, position})
        :ok
    end
  end

  defp entry_at!(position) do
    case :ets.lookup(@entries_table, position) do
      [{^position, entry}] ->
        entry

      [] ->
        raise "EventStore workflow index refers to missing position #{position}"
    end
  end

  defp take_entries_after(position, limit) do
    case :ets.next(@entries_table, position) do
      :"$end_of_table" ->
        []

      next_position ->
        take_entries_from(next_position, limit, [])
    end
  end

  defp take_entries_from(_position, 0, acc) do
    Enum.reverse(acc)
  end

  defp take_entries_from(:"$end_of_table", _remaining, acc) do
    Enum.reverse(acc)
  end

  defp take_entries_from(position, remaining, acc) do
    entry = entry_at!(position)

    take_entries_from(
      :ets.next(@entries_table, position),
      remaining - 1,
      [entry | acc]
    )
  end
end
