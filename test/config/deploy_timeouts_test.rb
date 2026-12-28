require "test_helper"

# A request to Conductor crosses three budgets, innermost first:
#
#   Rails (the runner's own deadline) -> Thruster -> kamal-proxy -> client
#
# Thruster sits in front of Puma (Dockerfile CMD `bin/thrust`), and its
# HTTP_WRITE_TIMEOUT defaults to 30s. When a response takes longer, Thruster
# closes the upstream connection, kamal-proxy reads EOF and renders its own HTML
# 502 page — while Rails logs `Completed 200 OK`. Raising kamal-proxy's
# response_timeout to 120 (ADR 0005) did nothing for any call between 30s and
# 120s, because the 30s cut sat underneath it. Seen live: proxy 502 at 30.557s,
# 2ms after Rails completed a runner call in 30.547s.
#
# So the outer budget must be the binding one: the proxy decides when a slow
# request is given up on, never a layer the operator forgot was there.
class DeployTimeoutsTest < ActiveSupport::TestCase
  test "Thruster's write timeout outlasts the proxy's response timeout" do
    write_timeout = DeployContract.clear_env["HTTP_WRITE_TIMEOUT"]

    assert write_timeout, "HTTP_WRITE_TIMEOUT unset — Thruster defaults to 30s and cuts every slower response"
    assert_operator Integer(write_timeout), :>, DeployContract.proxy_response_timeout
  end
end
