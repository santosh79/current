defmodule Current.Consensus.FailedEventsLog do
  use Agent

  @moduledoc "In-memory rejected commits, rebuilt from the consensus WAL."

  @type entry :: %{
          index: pos_integer(),
          event: Current.Event.t(),
          reason: term()
        }
  @type state :: %{optional(pos_integer()) => entry()}

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(_opts \\ []) do
    Agent.start_link(
      fn -> %{} end,
      name: __MODULE__
    )
  end

  @spec put(pos_integer(), Current.Event.t(), term()) :: :ok
  def put(index, event, reason) do
    Agent.update(__MODULE__, &Map.put(&1, index, %{index: index, event: event, reason: reason}))
  end

  @spec get_entry(pos_integer()) :: {:ok, entry()} | {:error, :not_found}
  def get_entry(index) do
    Agent.get(__MODULE__, fn state ->
      case Map.fetch(state, index) do
        {:ok, entry} -> {:ok, entry}
        :error -> {:error, :not_found}
      end
    end)
  end

  @spec entries() :: [entry()]
  def entries do
    Agent.get(__MODULE__, fn state ->
      state |> Map.values() |> Enum.sort_by(& &1.index)
    end)
  end

  @spec get(Current.Id.t()) ::
          {:ok, Current.Event.t()} | {:error, :not_found}
  def get(event_id) do
    case entries() |> Enum.reverse() |> Enum.find(&(&1.event.id == event_id)) do
      nil -> {:error, :not_found}
      entry -> {:ok, entry.event}
    end
  end

  @spec all() :: [Current.Event.t()]
  def all do
    Enum.map(entries(), & &1.event)
  end
end
