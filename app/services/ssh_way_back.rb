require "securerandom"

# The server's own way back from a change to its firewall and SSH.
#
# Hardening checks the deploy user BEFORE it changes either, and nothing it can check
# beforehand proves that the way in survives: a firewall rule from before can start to
# count, a login method can be the one in use. So the server restores both by itself
# when the time is up, unless a NEW login has said that it got in. It needs nothing
# from Conductor for that, and a reboot does not make it forget.
#
#   arm      keeps a copy of what is there and starts the clock (a systemd unit).
#   guard    wraps every change: no running clock of this run, no change.
#   reached  run over a new login, which is the proof. It stops the clock.
#
# ONE RUN AT A TIME, and the server sees to it. The state belongs to the run whose token
# is in `armed`, and a second run is refused until that one was reached or undone. So
# the copies are always those from before the first change, and a step of an older run
# that arrives late finds a token that is not its own.
#
# The lock is the kernel's, on an open file: it ends with whoever held it, so nothing
# that is cut off leaves it behind. arm, reached and the end of a restore hold it, and so
# does a change for as long as it runs.
#
# Exactly one of "restore" and "reached" wins: both rename the same file.
class SshWayBack
  MINUTES = 10
  DIR = "/var/lib/conductor-prepare".freeze
  LOCK = "#{DIR}.lock".freeze
  UNIT = "conductor-prepare-undo.service".freeze
  UNIT_FILE = "/etc/systemd/system/#{UNIT}".freeze
  CHANGE_UNIT = "conductor-prepare-change.service".freeze
  # Everything HardenServer changes that decides who gets in.
  FILES = %w[/etc/ssh/sshd_config.d/10-hardening.conf /etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/ufw.conf /etc/default/ufw
             /etc/fail2ban/jail.d/00-conductor-allowlist.local].freeze
  PROMISE = "The server itself undoes what this run changed in its firewall, fail2ban and SSH within " \
            "#{MINUTES} minutes; prepare it again after that.".freeze

  # n sleeps at most, so a clock that is set back cannot put it off for ever.
  #
  # A change looks for `armed` from inside its unit. So one that got past the look is
  # killed here with the unit, and one that starts later finds it gone. systemd may fail to
  # end one: that must not keep the server from going back, so the wait for the lock is
  # short, and a second pass undoes what it still did. That one does need the lock, or the
  # change could outlast it too. Without the lock systemd runs all of this again.
  #
  # SSH is started if it is down: a server that lost its power in the middle of the change can
  # have come up with half a file, and so without SSH.
  #
  # fail2ban comes last and may fail, for a server without it. Its bans are lifted: one of
  # them can be why nobody got in, and it keeps them over a restart.
  #
  # A step that fails ends the script with `firing` and the copies still there, and
  # systemd runs it again. The tidying up is under the lock: an arm that came in between
  # would lose its unit to it. The state goes before the unit, on the disk as well: cut off
  # between the two, a unit is left that does nothing. The other way round, a state would be
  # left that no unit ever ends.
  RESTORE = <<~SH.freeze
    PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin
    cd #{DIR} || exit 0
    n=0
    while [ -e armed ] && [ "$n" -lt #{MINUTES * 12} ] && [ "$(date +%s)" -lt "$(cat deadline)" ]; do sleep 5; n=$((n + 1)); done
    mv armed firing 2>/dev/null || [ -e firing ] || exit 0
    systemctl kill --signal=KILL #{CHANGE_UNIT} 2>/dev/null
    systemctl stop #{CHANGE_UNIT} 2>/dev/null
    exec 9>#{LOCK}
    flock -w 20 9
    for pass in 1 2; do
      for file in #{FILES.join(" ")}; do
        copy=saved/$(echo "$file" | tr / _)
        if [ -e "$copy" ]; then cp -p "$copy" "$file" || exit 1; else rm -f "$file" || exit 1; fi
      done
      ufw --force disable || exit 1
      if [ -e saved/firewall-was-on ]; then ufw --force enable || exit 1; fi
      systemctl daemon-reload || exit 1
      systemctl reset-failed ssh sshd 2>/dev/null
      systemctl reload-or-restart ssh || systemctl reload-or-restart sshd || exit 1
      fail2ban-client unban --all
      if [ -e saved/fail2ban-was-on ]; then systemctl restart fail2ban; else systemctl disable --now fail2ban; fi
      [ "$pass" = 2 ] || { sleep 15; flock -w 20 9 || exit 1; }
    done
    rm -rf #{DIR}.done
    mv #{DIR} #{DIR}.done || exit 1
    sync
    systemctl disable #{UNIT}
    rm -f #{UNIT_FILE}
    rm -rf #{DIR}.done
  SH

  AS_ROOT = 'as_root=""; [ "$(id -u)" = 0 ] || as_root="sudo -n"'.freeze

  def initialize(token: SecureRandom.hex(8))
    @token = token
  end

  # A state without `armed` and `firing` is what an attempt left that was cut off before
  # its clock started, or after it was stopped. With the lock held it is nobody's.
  #
  # After a reboot it waits for what it changes: a firewall or an SSH that is just starting
  # would read half of the old files and half of the new.
  #
  # `armed` comes last of the files, so whoever finds it finds a unit that can end it. That
  # unit is started again here, for a run that was cut off before it did so itself.
  def arm
    <<~SH
      #{AS_ROOT}
      $as_root sh <<'ROOT'
      set -e
      umask 077
      exec 9>#{LOCK}
      flock -w 30 9 || { echo "another preparation of this server is still at work; try again in a minute" >&2; exit 4; }
      if [ -e #{DIR}/armed ] || [ -e #{DIR}/firing ]; then
        systemctl enable #{UNIT} >/dev/null 2>&1 || true
        systemctl start --no-block #{UNIT} >/dev/null 2>&1 || true
        echo "another preparation of this server is under way or did not finish. The server ends it by itself within #{MINUTES} minutes; try again then" >&2
        exit 4
      fi
      rm -rf #{DIR}
      mkdir #{DIR}
      cd #{DIR}
      mkdir saved
      for file in #{FILES.join(" ")}; do
        [ ! -e "$file" ] || cp -p "$file" "saved/$(echo "$file" | tr / _)"
      done
      status=$(ufw status) || { echo "could not read the firewall's state" >&2; exit 4; }
      case "$status" in *"Status: active"*) touch saved/firewall-was-on ;; esac
      ! systemctl is-active --quiet fail2ban || touch saved/fail2ban-was-on
      cat > undo.sh <<'UNDO'
      #{RESTORE.strip}
      UNDO
      cat > unit <<'UNIT'
      [Unit]
      Description=Undo a server preparation that nobody could log in after
      ConditionPathExists=#{DIR}/undo.sh
      After=ufw.service ssh.service sshd.service fail2ban.service
      [Service]
      ExecStart=/bin/sh #{DIR}/undo.sh
      Restart=on-failure
      RestartSec=30
      [Install]
      WantedBy=multi-user.target
      UNIT
      chmod 644 unit
      mv unit #{UNIT_FILE}
      echo $(( $(date +%s) + #{MINUTES * 60} )) > deadline
      echo #{@token} > armed.new
      sync
      mv armed.new armed
      systemctl daemon-reload || true
      systemctl enable #{UNIT} >/dev/null 2>&1 || true
      systemctl restart #{UNIT} || true
      sleep 1
      { systemctl is-active --quiet #{UNIT} && systemctl is-enabled --quiet #{UNIT} && [ -e armed ]; } || {
        rm -f armed
        echo "the server could not start its own way back" >&2; exit 4; }
      echo GUARD_OK
      ROOT
    SH
  end

  # The change as root in its own unit. `sudo` in it does nothing: the real one can
  # start a session, which would take the command out of the unit. It is encoded because
  # systemd fills in ${...} in the arguments it is given. What the change starts does not
  # get the lock's file, or a service that stays would keep it.
  def guard(change)
    inside = <<~SH
      sudo() { "$@"; }
      exec 9>#{LOCK}
      flock -w 5 9 && [ "$(cat #{DIR}/armed 2>/dev/null)" = #{@token} ] || {
        echo "the time for this run is over, so nothing more was changed" >&2; exit 4; }
      (
      #{change.rstrip}
      ) 9>&-
    SH
    <<~SH
      #{AS_ROOT}
      $as_root systemd-run --quiet --collect --wait --pipe --unit=#{CHANGE_UNIT} --setenv=SSH_CLIENT="$SSH_CLIENT" /bin/sh -c 'change=$(echo #{[ inside ].pack("m0")} | base64 -d) && eval "$change"'
    SH
  end

  def reached
    <<~SH
      #{AS_ROOT}
      $as_root sh <<'ROOT'
      exec 9>#{LOCK}
      flock -w 30 9 && [ "$(cat #{DIR}/armed 2>/dev/null)" = #{@token} ] && mv #{DIR}/armed #{DIR}/reached || {
        echo "the time ran out and the server undid the changes" >&2; exit 4; }
      systemctl disable --now #{UNIT} >/dev/null 2>&1
      rm -rf #{DIR} #{UNIT_FILE}
      echo REACHED_OK
      ROOT
    SH
  end
end
