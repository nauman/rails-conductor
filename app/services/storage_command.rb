require "shellwords"

# The `aws` command line on a server, for a bucket at any vendor that speaks S3.
#
# The keys go in on the command's standard input. In front of the command, as they used to
# be, they are part of the shell's own command line, which every user of that server can
# read in the process list for as long as an upload takes.
class StorageCommand
  READ_KEYS = "IFS= read -r AWS_ACCESS_KEY_ID && IFS= read -r AWS_SECRET_ACCESS_KEY && " \
              "export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY".freeze

  def initialize(ssh, vendor, credential)
    @ssh = ssh
    @vendor = vendor
    @credential = credential
  end

  # words: what follows `aws`, each escaped here. Answers like SshConnection.
  # private_files: what it writes is for this user of the server only.
  def run(*words, private_files: false)
    @ssh.execute_with_status(line(*words, private_files: private_files), input: keys)
  end

  def line(*words, private_files: false)
    words += [ "--endpoint-url", endpoint ] if endpoint.present?
    [ ("umask 077" if private_files), READ_KEYS,
      "AWS_DEFAULT_REGION=#{esc(@vendor.region(@credential))} aws #{words.map { |word| esc(word) }.join(" ")}" ].compact.join(" && ")
  end

  # One line each. A key has no line break in it, but a pasted one may end in one.
  def keys = [ @credential.api_key, @credential.api_secret ].map { |key| "#{key.to_s.delete("\r\n")}\n" }.join

  private

  def endpoint = @vendor.endpoint(@credential)
  def esc(value) = Shellwords.escape(value.to_s)
end
