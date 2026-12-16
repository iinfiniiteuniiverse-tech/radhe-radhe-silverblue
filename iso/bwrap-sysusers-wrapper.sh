#!/bin/bash

for arg in "$@"; do
    if [[ "$arg" == "/usr/bin/systemd-sysusers" ]]; then
        export SYSTEMD_SYSUSERS_BYPASS=1
        break
    fi
done

exec /usr/bin/bwrap "$@"
