defmodule AshStorage.Changes.WriteAnalyzerAttributes do
  @moduledoc false
  # The change of a host's generated `:write_analyzer_attributes` action. It
  # sets the values an analyzer job put in the changeset's private context,
  # before the resource's global changes and validations run, and only for the
  # attributes the resource's analyzers name in `write_attributes`. An entry
  # that names another attribute, left from an earlier declaration, fails the
  # write, and nothing is written.
  use Ash.Resource.Change

  @context_key :ash_storage_write_attributes

  @doc false
  def context_key, do: @context_key

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def change(changeset, opts, _context) do
    allowed = opts[:attributes] || []

    given =
      changeset.context
      |> Map.get(:private, %{})
      |> Map.get(@context_key, %{})

    # The job gives attribute names as stored on the analyzer entry, strings
    allowed_names = Enum.map(allowed, &to_string/1)

    case given |> Map.keys() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in allowed_names)) do
      [] ->
        values =
          for attribute <- allowed,
              {:ok, value} <- [Map.fetch(given, to_string(attribute))],
              into: %{},
              do: {attribute, value}

        Ash.Changeset.force_change_attributes(changeset, values)

      undeclared ->
        Ash.Changeset.add_error(
          changeset,
          "#{Enum.map_join(undeclared, ", ", &inspect/1)} not among the attributes " <>
            "the analyzers of #{inspect(changeset.resource)} write"
        )
    end
  end
end
