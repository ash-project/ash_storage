defmodule AshStorage.Service.Context do
  @moduledoc """
  Context passed to all service callbacks.

  Contains the service-specific options along with broader context about the
  resource, attachment, actor, and tenant. This allows services to make
  decisions based on who is performing the operation and what resource /
  attachment it applies to.

  ## Fields

  - `:service_opts` - keyword options from the service's `{module, opts}`
    definition
  - `:service` - the name of the service, as the blob resource declares it
    (e.g. `:primary`), or `nil` when the service was not resolved by name
  - `:blob_resource` - the blob resource that declares the service, or `nil`
  - `:blob` - the blob row the call is for, when it is for an existing
    blob; `nil` for a new upload
  - `:state` - what the service returned as `:state` from `upload/3` for
    this blob, as the blob's row keeps it, or `nil`. A service that wraps
    others hands each its part. See "What a service keeps per blob" in
    `AshStorage.Service`.
  - `:resource` - the host resource module (e.g. `MyApp.Post`) when the call
    comes through one, or `nil`
  - `:attachment` - the attachment's definition, as `AshStorage.Info`
    returns it, or `nil`
  - `:actor` - the current actor, or `nil`
  - `:tenant` - the current tenant, or `nil`
  - `:content_type` - set by the URL calculations and
    `AshStorage.Operations.blob_url/2` to the recorded content type of the
    blob the URL is for; `nil` when unknown. `url/3` gets it in its
    `AshStorage.Service.UrlOptions` as well, and an upload's content type
    is in the source `upload/3` gets.
  - `:filename` - set by the URL calculations and
    `AshStorage.Operations.blob_url/2` to the filename of the blob the URL
    is for; `nil` when unknown. `url/3` gets it in its
    `AshStorage.Service.UrlOptions` as well, and an upload's filename is in
    the source `upload/3` gets.
  - `:parents` - the names of the services this one was reached through by
    `AshStorage.Services.child/2`, the nearest first; `[]` for a service
    the library calls itself

  The checksum an upload is verified against is in the source as well:
  `AshStorage.Service.Source`.

  ## Inspecting a context

  `inspect/1` of a context leaves out `:service_opts` and `:state`, which
  can hold credentials and a file's secrets, so that a context in a log
  line or an error report does not show them. A blob's `ash_storage`
  attribute, which holds the state on its row, is sensitive for the same
  reason, and `inspect/1` of a blob leaves it out. A changeset that sets
  that attribute still shows it: Ash leaves sensitive attributes out of a
  record, not out of a changeset's changes.

  ## Lifecycle

  Most callbacks see a Context constructed by the library from the blob
  resource's services. Custom flows can build one with `new/2` before
  invoking a service callback directly.
  """
  @derive {Inspect, except: [:service_opts, :state]}
  defstruct [
    :service,
    :blob_resource,
    :blob,
    :state,
    :resource,
    :attachment,
    :actor,
    :tenant,
    :content_type,
    :filename,
    service_opts: [],
    parents: []
  ]

  @type t :: %__MODULE__{
          service: atom() | nil,
          blob_resource: module() | nil,
          blob: struct() | nil,
          state: map() | nil,
          resource: module() | nil,
          attachment: struct() | nil,
          actor: term(),
          tenant: term(),
          content_type: String.t() | nil,
          filename: String.t() | nil,
          service_opts: keyword(),
          parents: [atom()]
        }

  @doc """
  Build a context from service opts and optional extras.

  Recognized keys in `extras`: `:service`, `:blob_resource`, `:blob`,
  `:state`, `:resource`, `:attachment`, `:actor`, `:tenant`, `:content_type`,
  `:filename`. Anything else is ignored.
  """
  def new(service_opts, extras \\ []) when is_list(service_opts) do
    %__MODULE__{
      service_opts: service_opts,
      service: Keyword.get(extras, :service),
      blob_resource: Keyword.get(extras, :blob_resource),
      blob: Keyword.get(extras, :blob),
      state: Keyword.get(extras, :state),
      resource: Keyword.get(extras, :resource),
      attachment: Keyword.get(extras, :attachment),
      actor: Keyword.get(extras, :actor),
      tenant: Keyword.get(extras, :tenant),
      content_type: Keyword.get(extras, :content_type),
      filename: Keyword.get(extras, :filename)
    }
  end
end
