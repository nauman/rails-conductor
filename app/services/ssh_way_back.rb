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
  #
  # A step that fails ends the script with `firing` and the copies still there, and
  # systemd runs it again. It restores twice: GATE looks and then the change is made,
  # and the second pass catches a change that slipped in between the two.
  RESTORE = <<~SH.freeze
    PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin
    cd #{DIR} || exit 0
    n=0
    while [ -e armed ] && [ "$n" -lt #{MINUTES * 12} ] && [ "$(date +%s)" -lt "$(cat deadline)" ]; do sleep 5; n=$((n + 1)); done
    mv armed firing 2>/dev/null || [ -e firing ] || exit 0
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
    systemctl disable #{UNIT}
    rm -f #{UNIT_FILE}
    rm -rf #{DIR}
  SH

  # Copies are kept only while a clock is still running on them (`again`). Those of an
  # attempt that never started one are old news.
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
    again=no
    [ ! -e armed ] || again=yes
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

  # Goes directly in front of the change, not at the top of a script that first does
  # slow things.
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
