defmodule AshStorage.BlobResource.Calculations.Sweepable do
  @moduledoc false
  # Whether a blob is one the sweep purges: a source blob, not marked for
  # purge, older than the blob resource's `grace_period` by its `updated_at`,
  # that no row of any attachment resource of the blob resource references.
  #
  # The attachment resources are looked up each time a query is built, so one
  # that appears after the blob resource compiled is part of the next query.
  # The blob resource, its grace period and the name of its primary key come
  # in the options: used in a filter, the calculation's context names no
  # resource.
  use Ash.Resource.Calculation

  require Ash.Expr

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def expression(opts, _context) do
    {amount, unit} = Keyword.fetch!(opts, :grace_period)
    key = Ash.Expr.ref(Keyword.fetch!(opts, :key))

    candidate =
      Ash.Expr.expr(
        is_nil(variant_of_blob_id) and state != :purging and updated_at < ago(^amount, ^unit)
      )

    opts
    |> Keyword.fetch!(:resource)
    |> AshStorage.BlobResource.Info.attachment_resources()
    |> Enum.reduce(candidate, fn attachment_resource, acc ->
      # an unrelated `exists` needs the struct when the resource is a value
      referenced = %Ash.Query.Exists{
        resource: attachment_resource,
        related?: false,
        path: [],
        at_path: [],
        expr: Ash.Expr.expr(blob_id == parent(^key))
      }

      Ash.Expr.expr(^acc and not (^referenced))
    end)
  end
end
