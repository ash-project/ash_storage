defmodule AshStorage.Verifiers.ValidateAttachChanges do
  @moduledoc false
  # A change that attaches from an argument names an attachment and an argument.
  # A wrong name would otherwise only show when the action runs. A change that
  # names one of the removed file-argument modules compiles without a word and
  # raises whenever the action is called, so it is pointed at here as well. The
  # removed modules are compared by name only; they no longer exist to load.
  # `attach_blob/2` takes a signed blob id, a string, which the blob resource's
  # `signing_secret` verifies: an argument of another type would refuse every
  # id in its cast, and a blob resource without a secret raises at the attach.
  # `attach_file/2` takes one file: an argument that holds a list would only
  # fail once the action is called with one.
  use Spark.Dsl.Verifier

  @changes [AshStorage.Changes.AttachFileArgument, AshStorage.Changes.AttachBlob]
  @removed [AshStorage.Changes.HandleFileArgument, AshStorage.Changes.AttachFile]

  def verify(dsl_state) do
    resource = Spark.Dsl.Verifier.get_persisted(dsl_state, :module)
    attachments = dsl_state |> AshStorage.Info.attachments() |> Enum.map(& &1.name)
    blob_resource = Spark.Dsl.Extension.get_opt(dsl_state, [:storage], :blob_resource)

    dsl_state
    |> Ash.Resource.Info.actions()
    |> Enum.filter(&(&1.type in [:create, :update]))
    |> Enum.flat_map(fn action -> Enum.map(action.changes, &{action, &1}) end)
    |> Enum.reduce_while(:ok, fn {action, entry}, :ok ->
      case check_entry(action, entry, {attachments, blob_resource}) do
        nil ->
          {:cont, :ok}

        message ->
          {:halt,
           {:error,
            Spark.Error.DslError.exception(
              module: resource,
              path: [:actions, action.name],
              message: message
            )}}
      end
    end)
  end

  # An action's `changes` also holds its `validate` entries; only changes are
  # looked at, and only in the two shapes a `change` takes
  defp check_entry(action, %Ash.Resource.Change{change: {module, opts}}, attachments)
       when is_atom(module) and is_list(opts) do
    if Keyword.keyword?(opts), do: check(action, {module, opts}, attachments)
  end

  defp check_entry(action, %Ash.Resource.Change{change: module}, attachments)
       when is_atom(module),
       do: check(action, module, attachments)

  defp check_entry(_action, _entry, _attachments), do: nil

  defp check(action, {module, opts}, _attachments) when module in @removed,
    do: removed(action, module, replacement(opts[:attachment], opts[:argument]))

  defp check(action, module, _attachments) when module in @removed,
    do: removed(action, module, "attach_file/2")

  defp check(action, {AshStorage.Changes.AttachBlob, opts}, {attachments, blob_resource}) do
    problem(action, opts, attachments) || signed_id_problem(action, opts, blob_resource)
  end

  defp check(action, {module, opts}, {attachments, _blob_resource}) when module in @changes,
    do: problem(action, opts, attachments) || several_files_problem(action, opts)

  defp check(_action, _change, _attachments), do: nil

  defp several_files_problem(action, opts) do
    argument = argument(action, opts)

    if match?({:array, _}, argument.type) do
      "action #{inspect(action.name)} attaches #{inspect(opts[:attachment])} from the " <>
        "argument #{inspect(argument.name)}, of type #{inspect(argument.type)}. " <>
        "attach_file/2 takes one file: declare it as " <>
        "`argument #{inspect(argument.name)}, :file`. To attach several files, call " <>
        "AshStorage.Operations.attach/4 for each of them"
    end
  end

  defp argument(action, opts), do: Enum.find(action.arguments, &(&1.name == opts[:argument]))

  defp signed_id_problem(action, opts, blob_resource) do
    argument = argument(action, opts)

    cond do
      not string_type?(argument.type) ->
        "action #{inspect(action.name)} attaches #{inspect(opts[:attachment])} from the " <>
          "argument #{inspect(argument.name)}, of type #{inspect(argument.type)}. " <>
          "attach_blob/2 takes one signed blob id, a string: declare it as " <>
          "`argument #{inspect(argument.name)}, :string`" <> array_note(argument.type)

      blob_resource && is_nil(AshStorage.BlobResource.Info.signing_secret(blob_resource)) ->
        "action #{inspect(action.name)} attaches #{inspect(opts[:attachment])} from a signed " <>
          "blob id, which #{inspect(blob_resource)} verifies with its signing_secret, but it " <>
          "has none. Set signing_secret in its blob section"

      true ->
        nil
    end
  end

  defp string_type?(Ash.Type.String), do: true

  defp string_type?(type) when is_atom(type) do
    Ash.Type.NewType.new_type?(type) and string_type?(Ash.Type.NewType.subtype_of(type))
  end

  defp string_type?(_type), do: false

  defp array_note({:array, _}), do: ". An attach takes one id at a time"
  defp array_note(_type), do: ""

  defp replacement(nil, _argument), do: "attach_file/2"

  defp replacement(attachment, argument) when argument in [nil, attachment],
    do: "change attach_file(#{inspect(attachment)})"

  defp replacement(attachment, argument),
    do: "change attach_file(#{inspect(attachment)}, argument: #{inspect(argument)})"

  defp removed(action, module, replacement) do
    "action #{inspect(action.name)} uses #{inspect(module)}, which was removed, so the " <>
      "action raises when it is called. Use #{replacement} instead; see " <>
      "AshStorage.Changes.Builtins.attach_file/2"
  end

  defp problem(action, opts, attachments) do
    attachment = opts[:attachment]
    argument = opts[:argument]

    cond do
      attachment not in attachments ->
        "action #{inspect(action.name)} attaches to #{inspect(attachment)}, which is not an " <>
          "attachment of this resource. Declared attachments: #{inspect(attachments)}"

      argument not in Enum.map(action.arguments, & &1.name) ->
        "action #{inspect(action.name)} attaches #{inspect(attachment)} from the argument " <>
          "#{inspect(argument)}, which the action does not have"

      true ->
        nil
    end
  end
end
