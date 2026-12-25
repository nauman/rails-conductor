# The server's own way back from a change to its firewall and SSH.
#
# Hardening checks the deploy user BEFORE it changes either, and nothing it can check
# beforehand proves that the way in survives: a firewall rule from before can start to
# count, a login method can be the one in use. So the server restores both by itself
# when the time is up, unless a NEW login has said that it got in. It needs nothing
# from Conductor for that, and a reboot does not make it forget.
#
#   ARM      keeps a copy of what is there and starts the clock (a systemd unit).
#   guard    wraps every change: no running clock, no change. The change runs as a unit
#            of its own and looks at the clock from inside it. So whatever got past the
#            look is in that unit, and the restore ends the unit before it restores: a
#            change that stalled halfway cannot go on afterwards.
#   REACHED  run over a new login, which is the proof. It stops the clock.
#
# Exactly one of "restore" and "reached" wins: both rename the same file.
#
# A second run before the first one's time is up keeps the FIRST run's copies. By then
# the server is no longer as it was, and going back means to before all of it.
class SshWayBack
  MINUTES = 10
  DIR = "/var/lib/conductor-prepare".freeze
  UNIT = "conductor-prepare-undo.service".freeze
  UNIT_FILE = "/etc/systemd/system/#{UNIT}".freeze
  CHANGE_UNIT = "conductor-prepare-change.service".freeze
  # Everything HardenServer changes that decides who gets in.
  FILES = %w[/etc/ssh/sshd_config.d/10-hardening.conf /etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/ufw.conf /etc/default/ufw].freeze
  PROMISE = "The server itself undoes what this run changed in its firewall and SSH within " \
            "#{MINUTES} minutes; prepare it again after that.".freeze

  # n sleeps at most, so a clock that is set back cannot put it off for ever.
  #
  # A step that fails ends the script with `firing` and the copies still there, and
  # systemd runs it again. The second pass is for the case that systemd could not end
  # the change: that must not keep the server from going back. The state goes before the
  # unit, in one step: cut off between the two, a unit is left that does nothing, and not
  # a `firing` that no unit would ever end and every later run would wait for.
  RESTORE = <<~SH.freeze
    PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin
    cd #{DIR} || exit 0
    n=0
    while [ -e armed ] && [ "$n" -lt #{MINUTES * 12} ] && [ "$(date +%s)" -lt "$(cat deadline)" ]; do sleep 5; n=$((n + 1)); done
    mv armed firing 2>/dev/null || [ -e firing ] || exit 0
    systemctl kill --signal=KILL #{CHANGE_UNIT} 2>/dev/null
    systemctl stop #{CHANGE_UNIT} 2>/dev/null
    for pass in 1 2; do
      for file in #{FILES.join(" ")}; do
        copy=saved/$(echo "$file" | tr / _)
        if [ -e "$copy" ]; then cp -p "$copy" "$file" || exit 1; else rm -f "$file" || exit 1; fi
      done
      ufw --force disable || exit 1
      if [ -e saved/firewall-was-on ]; then ufw --force enable || exit 1; fi
      systemctl daemon-reload || exit 1
      systemctl try-reload-or-restart ssh || systemctl try-reload-or-restart sshd || exit 1
      [ "$pass" = 2 ] || sleep 15
    done
    rm -rf #{DIR}.done
    mv #{DIR} #{DIR}.done || exit 1
    systemctl disable #{UNIT}
    rm -f #{UNIT_FILE}
    rm -rf #{DIR}.done
  SH

  # Copies are kept only while a clock is still running on them (`again`). Those of an
  # attempt that never started one are old news.
  #
  # `armed` is looked at before `firing`, because the clock goes from the one to the
  # other: the other way round, one that runs out between the two looks is seen as
  # neither, and the hardened files would become the copies to go back to.
  ARM = <<~SH.freeze
    as_root=""; [ "$(id -u)" = 0 ] || as_root="sudo -n"
    $as_root sh <<'ROOT'
    set -e
    umask 077
    tries=0
    while [ -e #{DIR}/firing ] && [ "$tries" -lt 30 ]; do sleep 2; tries=$((tries + 1)); done
    mkdir -p #{DIR}
    cd #{DIR}
    again=no
    [ ! -e armed ] || again=yes
    [ ! -e firing ] || { echo "the server is still undoing an earlier run; try again in a minute" >&2; exit 4; }
    # KILL: a change ended by a plain stop would be reported as one that succeeded.
    systemctl kill --signal=KILL #{CHANGE_UNIT} 2>/dev/null || true
    systemctl stop #{CHANGE_UNIT} 2>/dev/null || true
    if [ "$again" = no ]; then
      rm -rf saved; mkdir saved
      for file in #{FILES.join(" ")}; do
        [ ! -e "$file" ] || cp -p "$file" "saved/$(echo "$file" | tr / _)"
      done
      status=$(ufw status) || { echo "could not read the firewall's state" >&2; exit 4; }
      case "$status" in *"Status: active"*) touch saved/firewall-was-on ;; esac
    fi
    cat > undo.new <<'UNDO'
    #{RESTORE.gsub("\n", "\n    ").strip}
    UNDO
    mv undo.new undo.sh
    cat > #{UNIT_FILE} <<'UNIT'
    [Unit]
    Description=Undo a server preparation that nobody could log in after
    ConditionPathExists=#{DIR}/undo.sh
    [Service]
    ExecStart=/bin/sh #{DIR}/undo.sh
    Restart=on-failure
    RestartSec=30
    [Install]
    WantedBy=multi-user.target
    UNIT
    chmod 644 #{UNIT_FILE}
    echo $(( $(date +%s) + #{MINUTES * 60} )) > deadline.new
    mv deadline.new deadline
    [ "$again" = yes ] || touch armed
    systemctl daemon-reload || true
    systemctl enable #{UNIT} >/dev/null 2>&1 || true
    systemctl restart #{UNIT} || true
    sleep 1
    { systemctl is-active --quiet #{UNIT} && systemctl is-enabled --quiet #{UNIT} && [ -e armed ]; } || {
      [ "$again" = yes ] || rm -f armed
      echo "the server could not start its own way back" >&2; exit 4; }
    echo GUARD_OK
    ROOT
  SH

  GATE = <<~SH.freeze
    test -e #{DIR}/armed || { echo "the time for this run is over, so nothing more was changed" >&2; exit 4; }
  SH

  # The change as root in its own unit. `sudo` in it does nothing: the real one can
  # start a session, which would take the command out of the unit. It is encoded because
  # systemd fills in ${...} in the arguments it is given.
  def self.guard(change)
    inside = "sudo() { \"$@\"; }\n#{GATE}#{change}"
    <<~SH
      as_root=""; [ "$(id -u)" = 0 ] || as_root="sudo -n"
      $as_root systemd-run --quiet --collect --wait --pipe --unit=#{CHANGE_UNIT} --setenv=SSH_CLIENT="$SSH_CLIENT" /bin/sh -c 'change=$(echo #{[ inside ].pack("m0")} | base64 -d) && eval "$change"'
    SH
  end

  REACHED = <<~SH.freeze
    sudo -n mv #{DIR}/armed #{DIR}/reached || { echo "the time ran out and the server undid the changes" >&2; exit 4; }
    sudo -n systemctl disable --now #{UNIT} >/dev/null 2>&1
    sudo -n rm -rf #{DIR} #{UNIT_FILE}
    echo REACHED_OK
  SH
end
