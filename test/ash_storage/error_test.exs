defmodule AshStorage.ErrorTest do
  use ExUnit.Case, async: true

  alias AshStorage.Error

  defmodule Failing do
    @moduledoc false
    # A resource whose action fails with the storage error it is given
    use Ash.Resource, domain: AshStorage.Test.OpenDomain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      create :fail do
        argument :error, :term, allow_nil?: false

        change fn changeset, _context ->
          Ash.Changeset.before_action(changeset, fn changeset ->
            Ash.Changeset.add_error(changeset, Ash.Changeset.get_argument(changeset, :error))
          end)
        end
      end
    end
  end

  # One of each, with every field set, and a reason that is not an option value
  @errors [
    {%Error.NotFound{service: :primary, operation: :download, key: "a/b.txt"}, Ash.Error.Invalid,
     "no file found (in :download, of service :primary, for key \"a/b.txt\")"},
    {%Error.Denied{service: :primary, operation: :upload, key: "k", reason: "AccessDenied"},
     Ash.Error.Forbidden,
     "access denied by the storage service: \"AccessDenied\" (in :upload, of service :primary, for key \"k\")"},
    {%Error.Unavailable{service: :primary, operation: :delete, key: "k", reason: 503},
     Ash.Error.Unknown,
     "the storage service is unavailable: status 503 (in :delete, of service :primary, for key \"k\")"},
    {%Error.Invalid{operation: :head, key: "k", reason: :missing_credentials}, Ash.Error.Invalid,
     "invalid storage request: :missing_credentials (in :head, for key \"k\")"},
    {%Error.ChecksumMismatch{
       operation: :upload,
       key: "k",
       algorithm: :sha256,
       expected: "abc=",
       actual: "def="
     }, Ash.Error.Invalid,
     "the sha256 checksum of the file does not match (in :upload, for key \"k\")"},
    {%Error.Unsupported{operation: :direct_upload, capability: :direct_upload},
     Ash.Error.Framework,
     "the storage service does not support :direct_upload (in :direct_upload)"},
    {%Error.NotDeclared{resource: AshStorage.Test.Post, kind: :variant, name: :thumb},
     Ash.Error.Invalid, "the variant :thumb is not declared on AshStorage.Test.Post"},
    {%Error.VariantUnavailable{blob_id: "b-1", variant: :thumb, reason: :in_progress},
     Ash.Error.Invalid, "the variant :thumb of the blob \"b-1\" is not available: :in_progress"},
    {%Error.PurgeRefused{blob_id: "b-1", reason: :file_not_deleted}, Ash.Error.Invalid,
     "AshStorage did not purge the blob \"b-1\": its file could not be deleted"}
  ]

  describe "messages" do
    for {error, _class, message} <- @errors do
      test "of #{inspect(error.__struct__)}" do
        assert Exception.message(unquote(Macro.escape(error))) == unquote(message)
      end
    end

    test "leave out what is not known" do
      assert Exception.message(%Error.NotFound{}) == "no file found"
      assert Exception.message(%Error.Unavailable{}) == "the storage service is unavailable"

      assert Exception.message(%Error.Unsupported{}) ==
               "the storage service does not support this request"
    end

    test "print no term of unknown content" do
      # a reason that is not a status, a code or an atom, as a careless
      # service might give, holding an option value
      for reason <- [
            %{secret_access_key: "very-secret"},
            {:bad_options, [secret_access_key: "very-secret"]}
          ],
          module <- [Error.Denied, Error.Unavailable, Error.Invalid, Error.Unsupported] do
        refute Exception.message(struct(module, reason: reason)) =~ "very-secret"
      end
    end
  end

  describe "classes" do
    for {error, class, _message} <- @errors do
      test "#{inspect(error.__struct__)} is reported inside #{inspect(class)}" do
        error = unquote(Macro.escape(error))

        assert %unquote(class){errors: [inner]} = Ash.Error.to_error_class(error)
        assert inner.__struct__ == error.__struct__
        assert Map.get(inner, :key) == Map.get(error, :key)
      end
    end

    test "an error a change returns reaches the caller inside its class" do
      for {error, class, message} <- @errors do
        assert {:error, %^class{errors: [returned]} = ash_error} =
                 Failing
                 |> Ash.Changeset.for_create(:fail, %{error: error})
                 |> Ash.create()

        assert returned.__struct__ == error.__struct__
        assert Exception.message(ash_error) =~ message
      end
    end
  end

  describe "a name that is not declared" do
    alias AshStorage.Operations

    test "an unknown attachment is the same error from every function of Operations" do
      post =
        AshStorage.Test.Post
        |> Ash.Changeset.for_create(:create, %{title: "t"})
        |> Ash.create!()

      calls = [
        attach: fn name ->
          Operations.attach(post, name, "very-secret", filename: "very-secret.txt")
        end,
        detach: fn name -> Operations.detach(post, name, blob_id: Ash.UUID.generate()) end,
        detach_all: fn name -> Operations.detach_all(post, name) end,
        purge: fn name -> Operations.purge(post, name, all: true) end,
        prepare_direct_upload: fn name ->
          Operations.prepare_direct_upload(AshStorage.Test.Post, name,
            filename: "very-secret.txt",
            byte_size: 5
          )
        end,
        sign_blob_id: fn name ->
          Operations.sign_blob_id(%AshStorage.Test.Blob{}, AshStorage.Test.Post, name)
        end,
        ensure_variant: fn name -> Operations.ensure_variant(post, name, :thumb) end
      ]

      for {function, call} <- calls, name <- [:nope, "nope"] do
        assert {:error, %Error.NotDeclared{} = error} = call.(name), "#{function}"
        assert error.resource == AshStorage.Test.Post
        assert error.kind == :attachment
        assert error.name == name

        assert Exception.message(error) ==
                 "the attachment #{inspect(name)} is not declared on AshStorage.Test.Post"

        refute inspect(error) =~ "very-secret"
      end
    end

    test "a declared attachment can still be named by a string" do
      post =
        AshStorage.Test.Post
        |> Ash.Changeset.for_create(:create, %{title: "t"})
        |> Ash.create!()

      assert {:ok, []} = Operations.detach_all(post, "documents")
    end
  end
end
