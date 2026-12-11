defmodule AshStorage.Service.MirrorTest do
  use ExUnit.Case, async: true

  alias AshStorage.Service.Context
  alias AshStorage.Service.Mirror
  alias AshStorage.Service.Test, as: TestService

  @primary_table :"#{__MODULE__}.Primary"
  @secondary_table :"#{__MODULE__}.Secondary"

  setup do
    services = [{TestService, name: @primary_table}, {TestService, name: @secondary_table}]
    {:ok, ctx: Context.new(services: services), services: services}
  end

  describe "upload/3" do
    test "writes to every child", %{ctx: ctx} do
      assert :ok == Mirror.upload("file.txt", "hello", ctx)

      assert TestService.exists?("file.txt", name: @primary_table)
      assert TestService.exists?("file.txt", name: @secondary_table)
    end

    test "returns {:ok, primary_attrs} when primary returns extra attrs" do
      defmodule PrimaryWithAttrs do
        use AshStorage.Test.StubService

        @impl true
        def upload(_, _, _), do: {:ok, %{encryption_key: "primary-key"}}
      end

      services = [
        {PrimaryWithAttrs, []},
        {TestService, name: @secondary_table}
      ]

      ctx = Context.new(services: services)

      assert {:ok, %{encryption_key: "primary-key"}} == Mirror.upload("file.txt", "hi", ctx)
    end

    test "halts and returns error if a child fails" do
      defmodule FailingChild do
        use AshStorage.Test.StubService

        @impl true
        def upload(key, _, _),
          do: {:error, %AshStorage.Error.Unavailable{operation: :upload, key: key, reason: 503}}
      end

      services = [
        {TestService, name: @primary_table},
        {FailingChild, []}
      ]

      ctx = Context.new(services: services)

      assert {:error, %AshStorage.Error.Unavailable{reason: 503}} =
               Mirror.upload("file.txt", "hi", ctx)

      assert TestService.exists?("file.txt", name: @primary_table)
    end
  end

  describe "download/2" do
    test "reads from primary when present", %{ctx: ctx} do
      TestService.upload("file.txt", "primary-bytes", Context.new(name: @primary_table))
      TestService.upload("file.txt", "secondary-bytes", Context.new(name: @secondary_table))

      assert {:ok, "primary-bytes"} = Mirror.download("file.txt", ctx)
    end

    test "falls through to secondary on NotFound", %{ctx: ctx} do
      TestService.upload("file.txt", "secondary-bytes", Context.new(name: @secondary_table))

      assert {:ok, "secondary-bytes"} = Mirror.download("file.txt", ctx)
    end

    test "returns NotFound when no child has the file", %{ctx: ctx} do
      assert {:error, %AshStorage.Error.NotFound{operation: :download, key: "missing.txt"}} =
               Mirror.download("missing.txt", ctx)
    end

    test "propagates non-not_found errors from primary" do
      defmodule ErroringPrimary do
        use AshStorage.Test.StubService

        @impl true
        def download(key, _),
          do:
            {:error,
             %AshStorage.Error.Unavailable{operation: :download, key: key, reason: :timeout}}
      end

      services = [
        {ErroringPrimary, []},
        {TestService, name: @secondary_table}
      ]

      ctx = Context.new(services: services)

      assert {:error, %AshStorage.Error.Unavailable{reason: :timeout}} =
               Mirror.download("file.txt", ctx)
    end
  end

  describe "exists?/2" do
    test "falls through to secondary on miss", %{ctx: ctx} do
      TestService.upload("file.txt", "data", Context.new(name: @secondary_table))

      assert {:ok, true} == Mirror.exists?("file.txt", ctx)
    end

    test "returns {:ok, false} when no child has the file", %{ctx: ctx} do
      assert {:ok, false} == Mirror.exists?("missing.txt", ctx)
    end
  end

  describe "delete/2" do
    test "deletes from every child", %{ctx: ctx} do
      Mirror.upload("file.txt", "data", ctx)
      assert :ok == Mirror.delete("file.txt", ctx)

      refute TestService.exists?("file.txt", name: @primary_table)
      refute TestService.exists?("file.txt", name: @secondary_table)
    end

    test "halts on first child error" do
      defmodule FailingDelete do
        use AshStorage.Test.StubService

        @impl true
        def delete(key, _),
          do: {:error, %AshStorage.Error.Denied{operation: :delete, key: key, reason: 403}}
      end

      services = [
        {FailingDelete, []},
        {TestService, name: @secondary_table}
      ]

      ctx = Context.new(services: services)
      TestService.upload("file.txt", "data", Context.new(name: @secondary_table))

      assert {:error, %AshStorage.Error.Denied{reason: 403}} = Mirror.delete("file.txt", ctx)
      assert TestService.exists?("file.txt", name: @secondary_table)
    end
  end

  describe "url/2 and direct_upload/2" do
    # Children that build different URLs, so the one used can be told apart
    setup do
      ctx =
        Context.new(
          services: [
            {TestService, name: @primary_table, base_url: "http://primary.test"},
            {TestService, name: @secondary_table, base_url: "http://secondary.test"}
          ]
        )

      %{ctx: ctx}
    end

    test "url/2 only consults the primary", %{ctx: ctx} do
      assert "http://primary.test/photo.jpg" == Mirror.url("photo.jpg", ctx)
    end

    test "direct_upload/2 only consults the primary", %{ctx: ctx} do
      assert {:ok, %{url: url, method: :put}} = Mirror.direct_upload("photo.jpg", ctx)
      assert url == "http://primary.test/direct/photo.jpg"
    end
  end

  describe "context propagation" do
    test "download propagates expected_md5 to the child (mismatch fails)", %{ctx: ctx} do
      Mirror.upload("file.txt", "hello", ctx)

      ctx_with_bad_md5 = Context.put_expected_md5(ctx, Base.encode64(:erlang.md5("not-hello")))

      assert {:error, %AshStorage.Error.ChecksumMismatch{}} =
               Mirror.download("file.txt", ctx_with_bad_md5)
    end

    test "download succeeds when expected_md5 matches", %{ctx: ctx} do
      Mirror.upload("file.txt", "hello", ctx)

      ctx_with_good_md5 = Context.put_expected_md5(ctx, Base.encode64(:erlang.md5("hello")))

      assert {:ok, "hello"} = Mirror.download("file.txt", ctx_with_good_md5)
    end

    test "fall-through to secondary still propagates expected_md5", %{ctx: ctx} do
      TestService.upload("file.txt", "secondary-bytes", Context.new(name: @secondary_table))

      good = Context.put_expected_md5(ctx, Base.encode64(:erlang.md5("secondary-bytes")))
      assert {:ok, "secondary-bytes"} = Mirror.download("file.txt", good)

      bad = Context.put_expected_md5(ctx, Base.encode64(:erlang.md5("wrong")))
      assert {:error, %AshStorage.Error.ChecksumMismatch{}} = Mirror.download("file.txt", bad)
    end
  end

  describe "missing :services" do
    test "raises a clear error when context has no :services" do
      ctx = Context.new([])

      assert_raise ArgumentError, ~r/Mirror requires runtime configuration/, fn ->
        Mirror.download("file.txt", ctx)
      end
    end
  end

  describe "expand_sugar/1" do
    test "rewrites {Mod, [mirrors: [...]]} into a Mirror tuple" do
      input =
        {TestService,
         [
           name: :primary,
           mirrors: [{TestService, name: :backup_a}, {TestService, name: :backup_b}]
         ]}

      assert Mirror.expand_sugar(input) ==
               {Mirror,
                services: [
                  {TestService, [name: :primary]},
                  {TestService, name: :backup_a},
                  {TestService, name: :backup_b}
                ]}
    end

    test "leaves tuples without :mirrors unchanged" do
      assert Mirror.expand_sugar({TestService, [name: :primary]}) ==
               {TestService, [name: :primary]}
    end

    test "treats an empty :mirrors list as a no-op" do
      assert Mirror.expand_sugar({TestService, [name: :primary, mirrors: []]}) ==
               {TestService, [name: :primary]}
    end

    test "preserves non-mirror keys in the primary's opts" do
      input =
        {AshStorage.Service.Disk,
         [root: "priv/storage", base_url: "/files", mirrors: [{TestService, name: :backup}]]}

      assert Mirror.expand_sugar(input) ==
               {Mirror,
                services: [
                  {AshStorage.Service.Disk, [root: "priv/storage", base_url: "/files"]},
                  {TestService, name: :backup}
                ]}
    end
  end
end
