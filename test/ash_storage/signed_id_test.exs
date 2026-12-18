defmodule AshStorage.SignedIdTest.Host do
  @moduledoc false
  # Blob and attachment resources from `AshStorage.Test.StorageResources`,
  # with `opts`, and a host `Post` of them with one attachment, `:cover`
  defmacro __using__(opts) do
    module = __CALLER__.module
    post = Module.concat(module, Post)

    quote do
      use AshStorage.Test.StorageResources, unquote(opts ++ [host: post])

      defmodule Post do
        @moduledoc false
        use Ash.Resource,
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage]

        ets do
          private? true
        end

        storage do
          service(:test)
          blob_resource(unquote(Module.concat(module, Blob)))
          attachment_resource(unquote(Module.concat(module, Attachment)))
          has_one_attached(:cover)
        end

        attributes do
          uuid_primary_key :id
        end

        actions do
          defaults [:read, :destroy, create: []]
        end
      end
    end
  end
end

defmodule AshStorage.SignedIdTest do
  # Signed blob ids (#110): what `Operations.sign_blob_id/4` signs, and what
  # `SignedId.verify/3` accepts
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [direct_upload!: 3, direct_upload!: 4, signing_secret: 0]
  import ExUnit.CaptureLog

  alias AshStorage.Operations
  alias AshStorage.Pipeline
  alias AshStorage.Pipeline.{Scope, SignedId}
  alias AshStorage.Test.{Blob, Post}
  alias AshStorage.Token

  defmodule OtherPost.Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      host: AshStorage.SignedIdTest.OtherPost
  end

  # Another host of the same blob resource, with an attachment of the same name
  defmodule OtherPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.SignedIdTest.OtherPost.Storage.Attachment)
      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  # An actor resource with a key of two parts
  defmodule CompositeActor do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    attributes do
      attribute :a, :string, primary_key?: true, allow_nil?: false, public?: true
      attribute :b, :string, primary_key?: true, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read]
    end
  end

  defmodule IntegerKey do
    @moduledoc false
    use AshStorage.SignedIdTest.Host, blob_key: :integer
  end

  defmodule StringKey do
    @moduledoc false
    use AshStorage.SignedIdTest.Host, blob_key: :string
  end

  defmodule ShortGrace do
    @moduledoc false
    use AshStorage.SignedIdTest.Host, grace_period: {2, :hour}
  end

  defmodule NoSecret do
    @moduledoc false
    use AshStorage.SignedIdTest.Host, signing_secret: nil
  end

  defmodule BadSecret do
    @moduledoc false
    use AshStorage.SignedIdTest.Host, signing_secret: {AshStorage.SignedIdTest, :empty_secret, []}
  end

  @doc false
  def empty_secret, do: ""

  @day 86_400
  @grace 48 * 3_600

  defp target(resource, name) do
    {:ok, target} = Pipeline.resolve(resource, name)
    target
  end

  defp verify(signed_id, resource, name, opts \\ []),
    do: SignedId.verify(signed_id, target(resource, name), Scope.from_opts(opts))

  defp sign!(blob, resource, name, opts \\ []) do
    {:ok, signed_id} = Operations.sign_blob_id(blob, resource, name, opts)
    signed_id
  end

  defp claims(signed_id) do
    [_, payload, _] = String.split(signed_id, ".")
    payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
  end

  # Signs the claims of `signed_id` again, changed by `fun`, with the times
  # `opts` give
  defp resign(signed_id, opts, fun \\ & &1) do
    claims = signed_id |> claims() |> Map.drop(["p", "i", "e"]) |> fun.()
    Token.sign(claims, signing_secret(), [purpose: :attach_blob] ++ opts)
  end

  defp now, do: System.system_time(:second)

  # The `u` claim an identity of `parts` would have, each part after its
  # length, as the library writes it
  defp digest_of(parts) do
    :sha256
    |> :crypto.hash(Enum.map(parts, &[<<byte_size(&1)::32>>, &1]))
    |> binary_part(0, 16)
    |> Base.url_encode64(padding: false)
  end

  # The digest of a `Post` record whose key is the empty string
  defp blank, do: digest_of(["record", inspect(Post), ""])

  # An id for `blob` whose `u` claim is `digest`, as if it were bound to it
  defp bound_to(blob, digest),
    do: resign(sign!(blob, Post, :cover_image), [], &Map.put(&1, "u", digest))

  defp blob!(content \\ "x"), do: direct_upload!(Post, :cover_image, content)

  defp aged!(blob, hours) do
    Ash.Seed.update!(blob, %{updated_at: DateTime.add(DateTime.utc_now(), -hours * 3_600)})
  end

  defp reload(blob), do: Ash.get!(blob.__struct__, blob.id, action: :read_blobs)

  describe "the claims" do
    test "name the blob, the host, the attachment, and nothing else by default" do
      blob = blob!()
      signed_id = sign!(blob, Post, :cover_image)

      assert %{"p" => "attach_blob", "i" => i, "e" => e} = claims = claims(signed_id)

      assert Map.drop(claims, ["p", "i", "e"]) == %{
               "b" => blob.id,
               "r" => "AshStorage.Test.Post",
               "a" => "cover_image"
             }

      assert e - i == @day
      assert {:ok, blob.id} == verify(signed_id, Post, :cover_image)
    end

    test "hold an integer and a string key as a string" do
      for host <- [IntegerKey.Post, StringKey.Post] do
        blob = direct_upload!(host, :cover, "x")
        signed_id = sign!(blob, host, :cover)

        assert claims(signed_id)["b"] == to_string(blob.id)
        assert {:ok, key} = verify(signed_id, host, :cover)
        assert key == to_string(blob.id)
      end
    end
  end

  describe "verify/3 refuses" do
    setup do
      %{signed_id: sign!(blob!(), Post, :cover_image)}
    end

    test "another host with the same attachment name", %{signed_id: signed_id} do
      assert verify(signed_id, OtherPost, :cover_image) == {:error, :invalid}
    end

    test "another attachment of the host", %{signed_id: signed_id} do
      assert verify(signed_id, Post, :documents) == {:error, :invalid}
    end

    test "a tampered id", %{signed_id: signed_id} do
      [version, payload, signature] = String.split(signed_id, ".")

      changed =
        claims(signed_id)
        |> Map.put("r", "AshStorage.SignedIdTest.OtherPost")
        |> Jason.encode!()
        |> Base.url_encode64(padding: false)

      assert verify(Enum.join([version, changed, signature], "."), OtherPost, :cover_image) ==
               {:error, :invalid}

      assert verify(Enum.join([version, payload, signature <> "A"], "."), Post, :cover_image) ==
               {:error, :invalid}

      assert verify(String.replace(signed_id, ".", "", global: false), Post, :cover_image) ==
               {:error, :invalid}
    end

    test "an id signed with another secret", %{signed_id: signed_id} do
      claims = signed_id |> claims() |> Map.drop(["p", "i", "e"])
      other = Token.sign(claims, "another-secret-of-at-least-32-bytes", purpose: :attach_blob)

      assert verify(other, Post, :cover_image) == {:error, :invalid}
    end

    test "a download token and anything that is not a token" do
      download = Token.sign(%{"s" => "k"}, signing_secret(), purpose: :download)

      for value <- [download, "", "not a token", nil, 5, %{}] do
        assert verify(value, Post, :cover_image) == {:error, :invalid}, inspect(value)
      end
    end

    test "a claim that does not name a blob", %{signed_id: signed_id} do
      for value <- [5, nil, ["x"]] do
        token = resign(signed_id, [], &Map.put(&1, "b", value))
        assert verify(token, Post, :cover_image) == {:error, :invalid}
      end
    end
  end

  describe "the tenant" do
    for config <- [:context, :attribute] do
      test "binds the id under #{config} multitenancy" do
        m = AshStorage.Test.MatrixConfig.build(unquote(config))
        other = AshStorage.Test.MatrixConfig.build(unquote(config))
        blob = direct_upload!(m.post, :doc, "x", m.caller)

        signed_id = sign!(blob, m.post, :doc, m.caller)
        untenanted = resign(signed_id, [], &Map.delete(&1, "n"))

        assert claims(signed_id)["n"] ==
                 to_string(Ash.ToTenant.to_tenant(m.caller[:tenant], m.blob))

        assert {:ok, _} = verify(signed_id, m.post, :doc, m.caller)
        assert verify(signed_id, m.post, :doc, []) == {:error, :invalid}
        assert verify(signed_id, m.post, :doc, other.caller) == {:error, :invalid}
        assert verify(untenanted, m.post, :doc, m.caller) == {:error, :invalid}
        assert {:ok, _} = verify(untenanted, m.post, :doc, [])
      end
    end

    test "a struct tenant and the value it stands for are the same tenant" do
      m = AshStorage.Test.MatrixConfig.build(:attribute)
      blob = direct_upload!(m.post, :doc, "x", m.caller)
      signed_id = sign!(blob, m.post, :doc, m.caller)

      assert {:ok, _} = verify(signed_id, m.post, :doc, tenant: m.caller[:tenant].id)
    end
  end

  describe "bind_actor?" do
    setup do
      %{blob: blob!(), actor: Ash.create!(OtherPost, %{}), other: Ash.create!(OtherPost, %{})}
    end

    test "binds a record, also as another load of it", %{blob: blob, actor: actor} = ctx do
      signed_id = sign!(blob, Post, :cover_image, actor: actor, bind_actor?: true)
      reloaded = OtherPost |> Ash.get!(actor.id) |> Ash.load!(:cover_image)

      assert is_binary(claims(signed_id)["u"])
      refute claims(signed_id)["u"] =~ actor.id
      assert {:ok, _} = verify(signed_id, Post, :cover_image, actor: actor)
      assert {:ok, _} = verify(signed_id, Post, :cover_image, actor: reloaded)
      assert verify(signed_id, Post, :cover_image, actor: ctx.other) == {:error, :invalid}
      assert verify(signed_id, Post, :cover_image, []) == {:error, :invalid}
      assert verify(signed_id, Post, :cover_image, actor: actor.id) == {:error, :invalid}
      assert verify(signed_id, Post, :cover_image, actor: %{id: actor.id}) == {:error, :invalid}
    end

    test "a record of another resource with the same key is another actor", ctx do
      signed_id = sign!(ctx.blob, Post, :cover_image, actor: ctx.actor, bind_actor?: true)
      same_key = struct(Post, id: ctx.actor.id)

      assert verify(signed_id, Post, :cover_image, actor: same_key) == {:error, :invalid}
    end

    test "a record whose key is nil, empty, or cannot be a string, has no identity", %{
      blob: blob
    } do
      for key <- [nil, "", %{a: 1}, {:x, 1}, [1, 2]] do
        actor = struct(Post, id: key)

        assert match?(
                 {:error, %Ash.Error.Changes.InvalidArgument{field: :bind_actor?}},
                 Operations.sign_blob_id(blob, Post, :cover_image,
                   actor: actor,
                   bind_actor?: true
                 )
               ),
               inspect(key)

        # an id whose `u` claim is what an empty key would digest to
        assert verify(bound_to(blob, blank()), Post, :cover_image, actor: actor) ==
                 {:error, :invalid},
               inspect(key)
      end
    end

    test "the empty string has no identity", %{blob: blob} do
      assert match?(
               {:error, %Ash.Error.Changes.InvalidArgument{field: :bind_actor?}},
               Operations.sign_blob_id(blob, Post, :cover_image, actor: "", bind_actor?: true)
             )

      bound = bound_to(blob, digest_of(["string", ""]))
      assert verify(bound, Post, :cover_image, actor: "") == {:error, :invalid}
    end

    test "a composite key is one identity, part by part", %{blob: blob} do
      actor = fn a, b -> struct(CompositeActor, a: a, b: b) end
      id_for = &sign!(blob, Post, :cover_image, actor: &1, bind_actor?: true)

      ab = id_for.(actor.("a", "b"))
      assert {:ok, _} = verify(ab, Post, :cover_image, actor: actor.("a", "b"))
      assert verify(ab, Post, :cover_image, actor: actor.("b", "a")) == {:error, :invalid}
      assert verify(ab, Post, :cover_image, actor: actor.("ab", "")) == {:error, :invalid}

      zero = id_for.(actor.("a\0b", "c"))
      assert {:ok, _} = verify(zero, Post, :cover_image, actor: actor.("a\0b", "c"))
      assert verify(zero, Post, :cover_image, actor: actor.("a", "b\0c")) == {:error, :invalid}

      for {a, b} <- [{"a", ""}, {"", "b"}, {"a", nil}] do
        assert match?(
                 {:error, %Ash.Error.Changes.InvalidArgument{field: :bind_actor?}},
                 Operations.sign_blob_id(blob, Post, :cover_image,
                   actor: actor.(a, b),
                   bind_actor?: true
                 )
               ),
               inspect({a, b})

        bound = bound_to(blob, digest_of(["record", inspect(CompositeActor), a, b || ""]))
        assert verify(bound, Post, :cover_image, actor: actor.(a, b)) == {:error, :invalid}
      end
    end

    test "binds a string and an integer, and keeps them apart", %{blob: blob} do
      by_string = sign!(blob, Post, :cover_image, actor: "1", bind_actor?: true)
      by_integer = sign!(blob, Post, :cover_image, actor: 1, bind_actor?: true)

      assert {:ok, _} = verify(by_string, Post, :cover_image, actor: "1")
      assert {:ok, _} = verify(by_integer, Post, :cover_image, actor: 1)
      assert verify(by_string, Post, :cover_image, actor: 1) == {:error, :invalid}
      assert verify(by_integer, Post, :cover_image, actor: "1") == {:error, :invalid}
      assert verify(by_string, Post, :cover_image, actor: "2") == {:error, :invalid}
    end

    test "refuses an actor without an identity", %{blob: blob} do
      for actor <- [nil, %{id: "1"}, :admin, {:user, 1}] do
        assert match?(
                 {:error, %Ash.Error.Changes.InvalidArgument{field: :bind_actor?}},
                 Operations.sign_blob_id(blob, Post, :cover_image,
                   actor: actor,
                   bind_actor?: true
                 )
               ),
               inspect(actor)
      end
    end

    test "is off by default: the id verifies for any actor", %{blob: blob, actor: actor} do
      signed_id = sign!(blob, Post, :cover_image, actor: actor)

      refute Map.has_key?(claims(signed_id), "u")

      for other <- [nil, actor, "someone", %{id: 1}] do
        assert {:ok, _} = verify(signed_id, Post, :cover_image, actor: other)
      end
    end
  end

  describe "the lifetime" do
    test "is a day by default, the grace period when that is shorter" do
      %{"i" => i, "e" => e} = claims(sign!(blob!(), Post, :cover_image))
      assert e - i == @day

      blob = direct_upload!(ShortGrace.Post, :cover, "x")
      %{"i" => i, "e" => e} = claims(sign!(blob, ShortGrace.Post, :cover))
      assert e - i == 2 * 3_600
    end

    test "follows :expires_in up to the grace period" do
      blob = blob!()

      %{"i" => i, "e" => e} = claims(sign!(blob, Post, :cover_image, expires_in: 60))
      assert e - i == 60

      %{"i" => i, "e" => e} = claims(sign!(blob, Post, :cover_image, expires_in: @grace))
      assert e - i == @grace

      assert match?(
               {:error, %Ash.Error.Changes.InvalidArgument{field: :expires_in}},
               Operations.sign_blob_id(blob, Post, :cover_image, expires_in: @grace + 1)
             )

      for bad <- [0, -1, 1.5, "60"] do
        assert_raise ArgumentError, fn ->
          Operations.sign_blob_id(blob, Post, :cover_image, expires_in: bad)
        end
      end
    end

    test "longer than the grace period is refused, also for an id signed under a longer one" do
      signed_id = sign!(blob!(), Post, :cover_image)

      assert verify(resign(signed_id, expires_in: @grace), Post, :cover_image) ==
               {:ok, claims(signed_id)["b"]}

      assert verify(resign(signed_id, expires_in: @grace + 1), Post, :cover_image) ==
               {:error, :invalid}

      blob = direct_upload!(ShortGrace.Post, :cover, "x")
      short = sign!(blob, ShortGrace.Post, :cover)

      assert verify(resign(short, expires_in: 2 * 3_600 + 1), ShortGrace.Post, :cover) ==
               {:error, :invalid}
    end

    test "an expired id is :expired, not :invalid" do
      signed_id = sign!(blob!(), Post, :cover_image)
      expired = resign(signed_id, issued_at: now() - 120, expires_in: 60)

      assert verify(expired, Post, :cover_image) == {:error, :expired}
    end
  end

  describe "sign_blob_id/4 refuses" do
    test "an unknown attachment" do
      assert {:error,
              %AshStorage.Error.NotDeclared{resource: Post, kind: :attachment, name: :nope}} =
               Operations.sign_blob_id(blob!(), Post, :nope)
    end

    test "a variant and a blob marked for purge" do
      source = blob!()

      variant =
        Ash.Seed.seed!(Blob, %{
          key: "variant-#{System.unique_integer([:positive])}",
          filename: "v.txt",
          service_name: "test",
          state: :stored,
          variant_of_blob_id: source.id,
          variant_name: "v",
          variant_digest: "d"
        })

      purging = Ash.Seed.update!(blob!(), %{state: :purging})

      for blob <- [variant, purging] do
        assert match?(
                 {:error, %AshStorage.Error.Invalid{reason: :not_attachable}},
                 Operations.sign_blob_id(blob, Post, :cover_image)
               )
      end
    end

    test "a blob of another blob resource, with an error" do
      blob = direct_upload!(IntegerKey.Post, :cover, "x")

      assert_raise ArgumentError, ~r/expected a blob of AshStorage.Test.Blob/, fn ->
        Operations.sign_blob_id(blob, Post, :cover_image)
      end
    end
  end

  # A blob is kept for the grace period after its `updated_at` when nothing
  # references it, and no id may outlive that
  describe "the stamp" do
    test "is left out while the blob outlives the id" do
      blob = aged!(blob!(), 40)
      sign!(blob, Post, :cover_image, expires_in: 3_600)

      assert reload(blob).updated_at == blob.updated_at
    end

    test "restarts the grace period of an unattached blob that would end first" do
      blob = aged!(blob!(), 40)
      %{"e" => e} = claims(sign!(blob, Post, :cover_image))

      stamped = reload(blob).updated_at
      assert DateTime.compare(stamped, blob.updated_at) == :gt
      assert DateTime.to_unix(stamped) + @grace >= e
    end

    test "is left out for an attached blob, which its detach stamps" do
      post = Ash.create!(Post, %{title: "p"})

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, "x", filename: "x.txt")

      blob = aged!(blob, 40)
      sign!(blob, Post, :cover_image)

      assert reload(blob).updated_at == blob.updated_at
    end
  end

  describe "the signing secret" do
    test "is required, and its absence raises naming the resource" do
      blob =
        Ash.Seed.seed!(NoSecret.Blob, %{
          key: "k-#{System.unique_integer([:positive])}",
          filename: "x.txt",
          service_name: "test",
          state: :stored
        })

      error =
        assert_raise ArgumentError, fn ->
          Operations.sign_blob_id(blob, NoSecret.Post, :cover)
        end

      assert Exception.message(error) =~ "AshStorage.SignedIdTest.NoSecret.Blob"
      assert Exception.message(error) =~ "signing_secret"

      assert_raise ArgumentError, ~r/signing_secret/, fn ->
        verify("anything", NoSecret.Post, :cover)
      end
    end

    test "a function that returns an invalid one raises from the token module" do
      blob =
        Ash.Seed.seed!(BadSecret.Blob, %{
          key: "k-#{System.unique_integer([:positive])}",
          filename: "x.txt",
          service_name: "test",
          state: :stored
        })

      assert_raise ArgumentError, ~r/the secret function returned an invalid secret/, fn ->
        Operations.sign_blob_id(blob, BadSecret.Post, :cover)
      end
    end

    test "never appears in an error, nor the id in the log" do
      blob = blob!()
      signed_id = sign!(blob, Post, :cover_image)
      [_, payload, signature] = String.split(signed_id, ".")
      forged = "v1.#{payload}.#{String.reverse(signature)}"
      Logger.put_module_level(SignedId, :debug)
      on_exit(fn -> Logger.delete_module_level(SignedId) end)

      log =
        capture_log([level: :debug], fn ->
          assert verify(signed_id, OtherPost, :cover_image) == {:error, :invalid}
          assert verify(signed_id, Post, :cover_image, tenant: "t") == {:error, :invalid}
          assert verify(signed_id, Post, :documents) == {:error, :invalid}

          expired = resign(signed_id, issued_at: now() - 120, expires_in: 60)
          assert verify(expired, Post, :cover_image) == {:error, :expired}

          assert verify(forged, Post, :cover_image) == {:error, :invalid}
          assert verify(blob.id, Post, :cover_image) == {:error, :invalid}
        end)

      assert log =~
               "attach_blob refused a signed blob id for AshStorage.SignedIdTest.OtherPost " <>
                 ":cover_image: it was signed for another resource"

      assert log =~ "the tenant does not match"
      assert log =~ "it was signed for another attachment"
      assert log =~ "it has expired"
      assert log =~ "it is not a signed blob id, or its signature does not match"

      refute log =~ payload
      refute log =~ signature
      refute log =~ String.reverse(signature)
      refute log =~ blob.id
      refute log =~ signing_secret()
    end
  end
end
