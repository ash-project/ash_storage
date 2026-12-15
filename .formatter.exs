# Used by "mix format"
spark_locals_without_parens = [
  analyze: 1,
  analyzer: 1,
  analyzer: 2,
  analyzer: 3,
  app_url_lifetime: 1,
  attachment_resource: 1,
  attribute_type: 1,
  base_url: 1,
  belongs_to_resource: 2,
  belongs_to_resource: 3,
  blob_resource: 1,
  content_types: 1,
  definition: 1,
  dependent: 1,
  generate: 1,
  grace_period: 1,
  has_many_attached: 1,
  has_many_attached: 2,
  has_one_attached: 1,
  has_one_attached: 2,
  host: 2,
  host: 3,
  max_size: 1,
  module: 1,
  path: 1,
  serve_through: 1,
  service: 1,
  service: 2,
  service: 3,
  signing_secret: 1,
  sort: 1,
  variant: 2,
  variant: 3,
  variant_timeout: 1,
  version: 1
]

[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  import_deps: [:ash, :spark],
  locals_without_parens: spark_locals_without_parens,
  export: [
    locals_without_parens: spark_locals_without_parens
  ]
]
