# The test domain's shared blob and polymorphic attachment resources
defmodule AshStorage.Test.Matrix.Plain do
  @moduledoc false
  use AshStorage.Test.MatrixResources,
    storage: {AshStorage.Test.Blob, AshStorage.Test.PolymorphicAttachment}
end

defmodule AshStorage.Test.Matrix.Context do
  @moduledoc false
  use AshStorage.Test.MatrixResources, multitenancy: :context
end

defmodule AshStorage.Test.Matrix.Attribute do
  @moduledoc false
  use AshStorage.Test.MatrixResources, multitenancy: :attribute
end

defmodule AshStorage.Test.Matrix.Actor do
  @moduledoc false
  use AshStorage.Test.MatrixResources, policies: :actor
end

defmodule AshStorage.Test.Matrix.Deny do
  @moduledoc false
  use AshStorage.Test.MatrixResources, policies: :deny
end

defmodule AshStorage.Test.Matrix.EmptyRead do
  @moduledoc false
  use AshStorage.Test.MatrixResources, primary_read: :nothing
end

defmodule AshStorage.Test.MatrixConfig do
  @moduledoc false
  # The resource configurations the attach matrix runs under. Each is a map:
  #
  #   * `:post`, `:blob`, `:attachment` - the three resources
  #   * `:caller` - the options the acting caller passes
  #   * `:inspect` - the options assertions read with: the caller's tenant and
  #     `authorize?: false`, since they check the library's bookkeeping
  #   * `:rows` - `:inspect` for reads of blob rows, through the library's
  #     read, which works whatever the primary read returns
  #   * `:attachment_rows` - the same for reads of attachment rows
  #   * `:gaps` - cells that fail under this configuration only, with the issue
  #     that explains them

  alias AshStorage.Test.Matrix

  def names, do: [:plain, :context, :attribute, :actor, :no_authorize, :deny, :empty_read]

  def build(:plain) do
    %{
      name: :plain,
      post: AshStorage.Test.Matrix.Plain.Post,
      blob: AshStorage.Test.Blob,
      attachment: AshStorage.Test.PolymorphicAttachment,
      caller: [],
      inspect: [authorize?: false],
      rows: [authorize?: false, action: :read_blobs],
      attachment_rows: [authorize?: false, action: :read_attachments],
      gaps: %{}
    }
  end

  def build(:context) do
    tenant = Ash.UUID.generate()
    resources(Matrix.Context, :context, [tenant: tenant], %{})
  end

  # A struct tenant, which reaches the data layer through `Ash.ToTenant`
  def build(:attribute) do
    tenant = %AshStorage.Test.Tenant{id: Ash.UUID.generate()}
    resources(Matrix.Attribute, :attribute, [tenant: tenant], %{})
  end

  def build(:actor) do
    resources(Matrix.Actor, :actor, [actor: %{id: "actor"}], %{})
  end

  # The `:actor` resources, called with `authorize?: false` and no actor: the
  # library's calls carry the caller's `authorize?`, so the policies are
  # skipped there too
  def build(:no_authorize) do
    resources(Matrix.Actor, :no_authorize, [authorize?: false], %{})
  end

  # Blob and attachment allow nothing but the library's calls
  def build(:deny) do
    resources(Matrix.Deny, :deny, [actor: %{id: "actor"}], %{})
  end

  # Blob and attachment resources whose primary read returns nothing: the
  # library reads through `:read_blobs` and `:read_attachments` only
  def build(:empty_read) do
    resources(Matrix.EmptyRead, :empty_read, [], %{})
  end

  defp resources(module, name, caller, gaps) do
    inspect = Keyword.take(caller, [:tenant]) ++ [authorize?: false]

    %{
      name: name,
      post: Module.concat(module, Post),
      blob: Module.concat(module, Blob),
      attachment: Module.concat(module, Attachment),
      caller: caller,
      inspect: inspect,
      rows: inspect ++ [action: :read_blobs],
      attachment_rows: inspect ++ [action: :read_attachments],
      gaps: gaps
    }
  end
end
