defmodule AshStorage.MixProject do
  use Mix.Project

  @description """
  An Ash extension for file storage, attachments, and variants.
  """

  @version "0.1.0"

  @source_url "https://github.com/ash-project/ash_storage"

  def project do
    [
      app: :ash_storage,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      consolidate_protocols: Mix.env() == :prod,
      package: package(),
      aliases: aliases(),
      deps: deps(),
      elixirc_paths: elixirc_paths(Mix.env()),
      dialyzer: [plt_add_apps: [:ash, :mix]],
      docs: &docs/0,
      description: @description,
      source_url: @source_url,
      homepage_url: "https://github.com/ash-project/ash_storage"
    ]
  end

  def cli do
    [
      preferred_envs: [
        "test.setup": :test,
        "test.reset": :test,
        "test.generate_migrations": :test
      ]
    ]
  end

  defp elixirc_paths(:test) do
    elixirc_paths(:dev) ++ ["test/support"]
  end

  defp elixirc_paths(:dev) do
    ["lib", "dev"]
  end

  defp elixirc_paths(_) do
    ["lib"]
  end

  defp docs do
    [
      main: "readme",
      # The demo application in dev/ is compiled in :dev, where the docs
      # are built, and is not part of the library
      filter_modules: fn module, _metadata ->
        not String.starts_with?(inspect(module), "Demo.")
      end,
      source_ref: "v#{@version}",
      extra_section: "GUIDES",
      before_closing_head_tag: fn type ->
        if type == :html do
          """
          <script>
            if (location.hostname === "hexdocs.pm") {
              var script = document.createElement("script");
              script.src = "https://plausible.io/js/script.js";
              script.setAttribute("defer", "defer")
              script.setAttribute("data-domain", "ashhexdocs")
              document.head.appendChild(script);
            }
          </script>
          """
        end
      end,
      extras: [
        {"README.md", title: "Home"},
        "documentation/topics/analyzers.md",
        "documentation/topics/variants.md",
        "documentation/topics/file-arguments.md",
        "documentation/topics/upload-rules.md",
        "documentation/topics/services.md",
        "documentation/topics/direct-uploads.md",
        "documentation/topics/storage-keys.md",
        "documentation/topics/serving.md",
        "documentation/topics/checksum-verification.md",
        "documentation/topics/authorization.md",
        "documentation/topics/database.md",
        "documentation/topics/purging-and-cleanup.md",
        "documentation/topics/stability.md",
        "documentation/topics/migrating-to-1.0.md",
        {"documentation/dsls/DSL-AshStorage.md",
         search_data: Spark.Docs.search_data_for(AshStorage)},
        {"documentation/dsls/DSL-AshStorage.BlobResource.md",
         search_data: Spark.Docs.search_data_for(AshStorage.BlobResource)},
        {"documentation/dsls/DSL-AshStorage.AttachmentResource.md",
         search_data: Spark.Docs.search_data_for(AshStorage.AttachmentResource)},
        "CHANGELOG.md"
      ],
      # CHANGELOG.md names functions and a module that are gone or hidden
      skip_code_autolink_to: [
        "AshStorage.resolve_key/3",
        "AshStorage.resolve_key_with_tenant/3",
        "AshStorage.Service.Context.put_expected_md5/2",
        "AshStorage.Service.stream_download/2",
        "AshStorage.VariantGenerator"
      ],
      groups_for_extras: [
        Tutorials: ~r'documentation/tutorials',
        "How To": ~r'documentation/how_to',
        Topics: ~r'documentation/topics',
        DSLs: ~r'documentation/dsls',
        "About AshStorage": [
          "CHANGELOG.md"
        ]
      ],
      groups_for_modules: [
        AshStorage: [
          AshStorage,
          AshStorage.Operations,
          AshStorage.DirectUpload,
          AshStorage.DirectUpload.Request,
          AshStorage.DirectUpload.Target
        ],
        "DSL Extensions": [
          AshStorage,
          AshStorage.BlobResource,
          AshStorage.AttachmentResource
        ],
        Behaviours: [
          AshStorage.Analyzer,
          AshStorage.Variant
        ],
        Changes: [
          AshStorage.Changes.Builtins
        ],
        Services: [
          AshStorage.Service,
          AshStorage.Services,
          AshStorage.Service.AzureBlob,
          AshStorage.Service.Conformance,
          AshStorage.Service.Context,
          AshStorage.Service.Disk,
          AshStorage.Service.Mirror,
          AshStorage.Service.S3,
          AshStorage.Service.Source,
          AshStorage.Service.Test,
          AshStorage.Service.UrlOptions
        ],
        Plugs: [
          AshStorage.Plug.Blobs,
          AshStorage.Plug.DiskServe,
          AshStorage.Plug.DiskUpload
        ],
        Utilities: [
          AshStorage.BlobState,
          AshStorage.Key
        ],
        Errors: [
          AshStorage.Error,
          AshStorage.Error.ChecksumMismatch,
          AshStorage.Error.Denied,
          AshStorage.Error.Invalid,
          AshStorage.Error.NotDeclared,
          AshStorage.Error.NotFound,
          AshStorage.Error.PurgeRefused,
          AshStorage.Error.UnknownService,
          AshStorage.Error.Unavailable,
          AshStorage.Error.Unsupported,
          AshStorage.Error.VariantUnavailable
        ],
        Checks: [
          AshStorage.Checks.AshStorageInteraction
        ],
        Introspection: [
          AshStorage.Info
        ]
      ]
    ]
  end

  defp package do
    [
      maintainers: [
        "Zach Daniel <zach@zachdaniel.dev>"
      ],
      licenses: ["MIT"],
      files: ~w(lib .formatter.exs mix.exs README* LICENSE* CHANGELOG*),
      links: %{
        "GitHub" => @source_url,
        "Discord" => "https://discord.gg/HTHRaaVPUc",
        "Website" => "https://ash-hq.org",
        "Forum" => "https://elixirforum.com/c/ash-framework-forum/",
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:ash, ash_version("~> 3.37")},
      {:spark, "~> 2.2 and >= 2.2.10"},
      {:igniter, "~> 0.5", optional: true},
      {:jason, "~> 1.2"},
      {:plug, "~> 1.14", optional: true},
      {:plug_crypto, "~> 1.2 or ~> 2.0", optional: true},
      {:mime, "~> 2.0", optional: true},
      {:req, "~> 0.7", optional: true},
      {:req_s3, "~> 0.2", optional: true},
      {:ash_oban, "~> 0.7", optional: true},
      {:ash_postgres, "~> 2.0", only: [:dev, :test]},
      # dev/test dependencies
      {:phoenix, "~> 1.7", only: :dev},
      {:phoenix_live_view, "~> 1.0", only: :dev},
      {:ash_phoenix, "~> 2.0", only: :dev},
      {:bandit, "~> 1.0", only: :dev},
      {:ex_doc, "~> 0.37-rc", only: [:dev, :test], runtime: false},
      {:ex_check, "~> 0.12", only: [:dev, :test]},
      {:credo, ">= 0.0.0", only: [:dev, :test], runtime: false},
      {:dialyxir, ">= 0.0.0", only: [:dev, :test], runtime: false},
      {:sobelow, ">= 0.0.0", only: [:dev, :test], runtime: false},
      {:git_ops, "~> 2.5", only: [:dev, :test]},
      {:mix_test_watch, "~> 1.0", only: :dev, runtime: false},
      {:simple_sat, ">= 0.0.0", only: :test},
      {:mix_audit, ">= 0.0.0", only: [:dev, :test], runtime: false}
    ]
  end

  defp ash_version(default_version) do
    case System.get_env("ASH_VERSION") do
      nil -> default_version
      "local" -> [path: "../ash", override: true]
      "main" -> [git: "https://github.com/ash-project/ash.git"]
      version -> "~> #{version}"
    end
  end

  defp aliases do
    [
      sobelow: "sobelow --skip",
      credo: "credo --strict",
      dev: "run --no-halt dev.exs --config config",
      "dev.setup": ["deps.get", "ash_postgres.create", "dev.migrate"],
      "dev.migrate": "ash_postgres.migrate --migrations-path dev/repo/migrations",
      "dev.generate_migrations":
        "ash_postgres.generate_migrations --domains Demo.Domain --snapshot-path dev/resource_snapshots --migration-path dev/repo/migrations",
      "dev.reset": ["ash_postgres.drop", "ash_postgres.create", "dev.migrate"],
      "test.setup": ["ash_postgres.create", "ash_postgres.migrate"],
      "test.reset": ["ash_postgres.drop", "test.setup"],
      "test.generate_migrations":
        "ash_postgres.generate_migrations --domains AshStorage.Test.PgDomain --snapshot-path priv/resource_snapshots --migration-path priv/test_repo/migrations",
      docs: [
        "spark.cheat_sheets",
        "docs",
        "spark.replace_doc_links"
      ],
      "spark.formatter":
        "spark.formatter --extensions AshStorage,AshStorage.BlobResource,AshStorage.AttachmentResource",
      "spark.cheat_sheets":
        "spark.cheat_sheets --extensions AshStorage,AshStorage.BlobResource,AshStorage.AttachmentResource"
    ]
  end
end
