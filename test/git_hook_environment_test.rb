require "test_helper"

# See the top of test_helper.rb. The same tests run from the pre-push hook, where git
# points every child process at the repository being pushed.
class GitHookEnvironmentTest < ActiveSupport::TestCase
  test "git started by a test does not see the repository a hook runs for" do
    helper = File.read(Rails.root.join("test/test_helper.rb"))[/^ENV\.delete_if .*GIT_.*$/]

    in_a_sandbox do |dir|
      real = File.join(dir, "real")
      elsewhere = File.join(dir, "elsewhere")
      FileUtils.mkdir_p(elsewhere)
      run_shell("git init -q #{real}")
      before = File.read(File.join(real, ".git/config"))

      script = %(#{helper}; Dir.chdir(ARGV[0]) { exit system("git", "init", "-q") })
      hook = { "GIT_DIR" => File.join(real, ".git"), "GIT_WORK_TREE" => real, "GIT_INDEX_FILE" => File.join(real, ".git/index") }
      _, status = Open3.capture2e(hook, RbConfig.ruby, "-e", script, elsewhere)

      assert status.success?
      assert_equal before, File.read(File.join(real, ".git/config"))
      assert File.directory?(File.join(elsewhere, ".git")), "git worked on the hook's repository instead"
    end
    assert_empty ENV.keys.grep(/\AGIT_/)
  end
end
