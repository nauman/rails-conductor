require "test_helper"

# The keys must reach `aws` and nothing else: on a server with more than one user, a
# command line is public.
class StorageCommandTest < ActiveSupport::TestCase
  Cred = Struct.new(:api_key, :api_secret, :account_id, :region, :endpoint, :jurisdiction, keyword_init: true)

  # Runs what it is given, as the server would, and keeps the command line.
  Local = Struct.new(:dir, :line) do
    def execute_with_status(command, input: nil)
      self.line = command
      out, status = Open3.capture2({ "PATH" => "#{dir}:/usr/bin:/bin", "HOME" => dir }, "/bin/sh", "-c", command, stdin_data: input.to_s, chdir: dir)
      { success: status.success?, output: out }
    end
  end

  def on_a_server
    in_a_sandbox do |dir|
      File.write("#{dir}/aws", <<~'SH')
        #!/bin/sh
        umask
        printf '%s|' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" "$AWS_DEFAULT_REGION" "$@"
        exit "${FAIL:-0}"
      SH
      File.chmod(0o755, "#{dir}/aws")
      yield Local.new(dir)
    end
  end

  SECRET = %q(s3'cr"t $(touch pwned) \ `id`).freeze

  test "the keys arrive whole, and are not in the command" do
    on_a_server do |server|
      cred = Cred.new(api_key: "AK ID\n", api_secret: SECRET, account_id: "acct")
      command = StorageCommand.new(server, BackupVendors["cloudflare_r2"], cred)
      res = command.run("s3", "cp", "/tmp/a b.gz", "s3://bucket/it's; touch pwned", private_files: true)
      assert res[:success]
      mask, args = res[:output].split("\n", 2)
      assert_equal "0077", mask
      assert_equal [ "AK ID", SECRET, "auto", "s3", "cp", "/tmp/a b.gz", "s3://bucket/it's; touch pwned",
                     "--endpoint-url", "https://acct.r2.cloudflarestorage.com" ], args.split("|")
      assert_not File.exist?("#{server.dir}/pwned")
      assert_no_match(/AK ID|cr"t|s3.cr/, server.line.gsub("s3 cp", ""))
    end
  end

  test "without keys nothing runs, and a failure of aws is a failure" do
    on_a_server do |server|
      line = StorageCommand.new(nil, BackupVendors["aws_s3"], Cred.new(region: "eu-west-1")).line("s3", "ls")
      assert_equal({ success: false, output: "" }, server.execute_with_status(line), "no input at all")
      assert_not server.execute_with_status("export FAIL=1; #{line}", input: "a\nb\n")[:success]
    end
  end
end
