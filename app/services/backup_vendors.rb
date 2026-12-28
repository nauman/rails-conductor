# S3-compatible backup destinations. Every vendor speaks the S3 API — they differ
# only by endpoint, region, and path-style addressing. One registry line per vendor;
# DatabaseBackup builds a single uniform `aws s3 cp` from this.
#
# A vendor resolves its config from a Credential (api_key = access key id,
# api_secret = secret, plus account_id / region / endpoint as needed).
module BackupVendors
  Vendor = Struct.new(:key, :label, :endpoint_fn, :default_region, :path_style, :fields, :regions, :keys_hint, :notes,
                      keyword_init: true) do
    def endpoint(cred) = endpoint_fn&.call(cred)
    def region(cred)   = cred.region.presence || default_region
    # Where its API answers, also for the vendor whose address the AWS CLI already knows.
    def api_url(cred) = endpoint(cred).presence || "https://s3.#{region(cred)}.amazonaws.com"
    # Which credential fields this vendor actually needs (drives the dynamic form).
    def needs?(field)  = fields.include?(field)
  end

  # Checked against docs.aws.amazon.com and docs.wasabi.com on 2026-12-26. A region that is
  # not here yet is only a missing line.
  AWS_REGIONS = {
    "us-east-1" => "N. Virginia", "us-east-2" => "Ohio", "us-west-1" => "N. California", "us-west-2" => "Oregon",
    "ca-central-1" => "Canada Central", "ca-west-1" => "Calgary", "mx-central-1" => "Mexico", "sa-east-1" => "São Paulo",
    "sa-west-1" => nil,
    "eu-west-1" => "Ireland", "eu-west-2" => "London", "eu-west-3" => "Paris", "eu-central-1" => "Frankfurt",
    "eu-central-2" => "Zurich", "eu-north-1" => "Stockholm", "eu-south-1" => "Milan", "eu-south-2" => "Spain",
    "ap-south-1" => "Mumbai", "ap-south-2" => "Hyderabad", "ap-southeast-1" => "Singapore", "ap-southeast-2" => "Sydney",
    "ap-southeast-3" => "Jakarta", "ap-southeast-4" => "Melbourne", "ap-southeast-5" => "Malaysia",
    "ap-southeast-6" => "New Zealand", "ap-southeast-7" => "Thailand", "ap-northeast-1" => "Tokyo",
    "ap-northeast-2" => "Seoul", "ap-northeast-3" => "Osaka", "ap-east-1" => "Hong Kong", "ap-east-2" => "Taipei",
    "me-south-1" => "Bahrain", "me-central-1" => "UAE", "il-central-1" => "Tel Aviv", "af-south-1" => "Cape Town",
    "us-gov-east-1" => "GovCloud East", "us-gov-west-1" => "GovCloud West"
  }.freeze

  WASABI_REGIONS = {
    "us-east-1" => "N. Virginia", "us-east-2" => "N. Virginia", "us-central-1" => "Texas", "us-west-1" => "Oregon",
    "us-west-2" => "San Jose", "ca-central-1" => "Toronto", "eu-central-1" => "Amsterdam", "eu-central-2" => "Frankfurt",
    "eu-west-1" => "United Kingdom", "eu-west-2" => "Paris", "eu-west-3" => "United Kingdom", "eu-south-1" => "Milan",
    "ap-northeast-1" => "Tokyo", "ap-northeast-2" => "Osaka", "ap-southeast-1" => "Singapore", "ap-southeast-2" => "Sydney"
  }.freeze

  # An R2 bucket made in a jurisdiction answers at that jurisdiction's address only.
  R2_JURISDICTIONS = { "eu" => "European Union", "us" => "United States", "fedramp" => "FedRAMP" }.freeze

  REGISTRY = {
    "wasabi" => Vendor.new(
      key: "wasabi", label: "Wasabi",
      endpoint_fn: ->(c) { "https://s3.#{c.region.presence || 'us-east-1'}.wasabisys.com" },
      default_region: "us-east-1", path_style: false, fields: %i[region], regions: WASABI_REGIONS,
      keys_hint: "Wasabi console, Access Keys, Create Access Key.",
      notes: [ "On its pay-as-you-go plan Wasabi bills every file for at least 90 days and at least 1 TB a month, " \
               "so keeping backups for less than 90 days saves nothing." ]
    ),
    "cloudflare_r2" => Vendor.new(
      key: "cloudflare_r2", label: "Cloudflare R2",
      endpoint_fn: ->(c) { "https://#{[ c.account_id, c.jurisdiction.presence ].compact.join('.')}.r2.cloudflarestorage.com" },
      default_region: "auto", path_style: false, fields: %i[account_id],
      keys_hint: "Cloudflare dashboard, R2, Manage API tokens: Object Read & Write, for this bucket only. " \
                 "Use the Access Key ID and Secret Access Key at the bottom, not the token value.",
      notes: [ "If you limit the token to certain IP addresses, allow your server's and this Conductor's." ]
    ),
    "aws_s3" => Vendor.new(
      key: "aws_s3", label: "Amazon S3", endpoint_fn: nil,
      default_region: "us-east-1", path_style: false, fields: %i[region], regions: AWS_REGIONS,
      keys_hint: "AWS console, IAM: a user that may list this bucket and read, write and delete objects in it.",
      notes: []
    ),
    "backblaze_b2" => Vendor.new(
      key: "backblaze_b2", label: "Backblaze B2",
      endpoint_fn: ->(c) { "https://s3.#{c.region.presence || 'us-west-004'}.backblazeb2.com" },
      default_region: "us-west-004", path_style: false, fields: %i[region],
      keys_hint: "Backblaze, Application Keys: read and write, for this bucket.", notes: []
    ),
    "do_spaces" => Vendor.new(
      key: "do_spaces", label: "DigitalOcean Spaces",
      endpoint_fn: ->(c) { "https://#{c.region.presence || 'nyc3'}.digitaloceanspaces.com" },
      default_region: "nyc3", path_style: false, fields: %i[region],
      keys_hint: "DigitalOcean, Spaces, Access Keys.", notes: []
    ),
    "minio" => Vendor.new(
      key: "minio", label: "MinIO / custom S3",
      endpoint_fn: ->(c) { c.endpoint },
      default_region: "us-east-1", path_style: true, fields: %i[endpoint region],
      keys_hint: "Any service that speaks the S3 API.", notes: []
    ),
    "local" => Vendor.new(
      key: "local", label: "Local (on the server)", endpoint_fn: nil,
      default_region: nil, path_style: false, fields: [], notes: []
    )
  }.freeze

  # The three offered first.
  MAIN = %w[wasabi cloudflare_r2 aws_s3].freeze

  module_function

  def [](key) = REGISTRY[key.to_s]
  def all = REGISTRY.values
  def s3_compatible = REGISTRY.values.reject { |v| v.key == "local" }
  def main = REGISTRY.values_at(*MAIN)
  def others = s3_compatible - main
end
