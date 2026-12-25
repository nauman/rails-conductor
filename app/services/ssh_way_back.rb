# The server's own way back from a change to its firewall and SSH.
#
# Hardening checks the deploy user BEFORE it changes either, and nothing it can check
# beforehand proves that the way in survives: a firewall rule from before can start to
# count, a login method can be the one in use. So the server restores both by itself
# when the time is up, unless a NEW login has said that it got in. It needs nothing
# from Conductor for that, and a reboot does not make it forget.
#
#   ARM      keeps a copy of what is there and starts the clock (a systemd unit).
#   GATE     goes in front of every change: no running clock, no change. A worker that
#            stalled past the deadline must not harden a server that cannot go back.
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
  # Everything HardenServer changes that decides who gets in.
  FILES = %w[/etc/ssh/sshd_config.d/10-hardening.conf /etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/ufw.conf /etc/default/ufw].freeze
  PROMISE = "The server itself undoes what this run changed in its firewall and SSH within " \
            "#{MINUTES} minutes; prepare it again after that.".freeze

  # n sleeps at most, so a clock that is set back cannot put it off for ever.
  RESTORE = <<~SH.freeze
    PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin
    cd #{DIR} || exit 0
    n=0
    while [ -e armed ] && [ "$n" -lt #{MINUTES * 12} ] && [ "$(date +%s)" -lt "$(cat deadline)" ]; do sleep 5; n=$((n + 1)); done
    mv armed firing 2>/dev/null || [ -e firing ] || exit 0
    for file in #{FILES.join(" ")}; do
      copy=saved/$(echo "$file" | tr / _)
      if [ -e "$copy" ]; then cp -p "$copy" "$file"; else rm -f "$file"; fi
    done
    ufw --force disable
    if [ -e saved/firewall-was-on ]; then ufw --force enable; fi
    systemctl daemon-reload
    systemctl reload ssh || systemctl reload sshd || service ssh reload
    systemctl disable #{UNIT}
    rm -f #{UNIT_FILE}
    rm -rf #{DIR}
  SH

  ARM = <<~SH.freeze
    as_root=""; [ "$(id -u)" = 0 ] || as_root="sudo -n"
    $as_root sh <<'ROOT'
    set -e
    umask 077
    tries=0
    while [ -e #{DIR}/firing ] && [ "$tries" -lt 30 ]; do sleep 2; tries=$((tries + 1)); done
    [ ! -e #{DIR}/firing ] || { echo "the server is still undoing an earlier run; try again in a minute" >&2; exit 4; }
    mkdir -p #{DIR}
    cd #{DIR}
    if [ ! -e saved/complete ]; then
      rm -rf saved; mkdir saved
      for file in #{FILES.join(" ")}; do
        [ ! -e "$file" ] || cp -p "$file" "saved/$(echo "$file" | tr / _)"
      done
      status=$(ufw status) || { echo "could not read the firewall's state" >&2; exit 4; }
      case "$status" in *"Status: active"*) touch saved/firewall-was-on ;; esac
      touch saved/complete
    fi
    cat > undo.sh <<'UNDO'
    #{RESTORE.gsub("\n", "\n    ").strip}
    UNDO
    cat > #{UNIT_FILE} <<'UNIT'
    [Unit]
    Description=Undo a server preparation that nobody could log in after
    [Service]
    ExecStart=/bin/sh #{DIR}/undo.sh
    [Install]
    WantedBy=multi-user.target
    UNIT
    chmod 644 #{UNIT_FILE}
    echo $(( $(date +%s) + #{MINUTES * 60} )) > deadline
    touch armed
    systemctl daemon-reload
    systemctl enable #{UNIT} >/dev/null 2>&1
    systemctl restart #{UNIT}
    sleep 1
    systemctl is-active --quiet #{UNIT} || { rm -f armed; echo "the server could not start its own way back" >&2; exit 4; }
    echo GUARD_OK
    ROOT
  SH

  GATE = <<~SH.freeze
    { if [ "$(id -u)" = 0 ]; then test -e #{DIR}/armed; else sudo -n test -e #{DIR}/armed; fi; } || {
      echo "the time for this run is over, so nothing more was changed" >&2; exit 4; }
  SH

  REACHED = <<~SH.freeze
    sudo -n mv #{DIR}/armed #{DIR}/reached || { echo "the time ran out and the server undid the changes" >&2; exit 4; }
    sudo -n systemctl disable --now #{UNIT} >/dev/null 2>&1
    sudo -n rm -rf #{DIR} #{UNIT_FILE}
    echo REACHED_OK
  SH
end
