#!/bin/bash
# run.sh <scenario> <port>: seed and serve, wait until ready
cd /home/user/lookback
pkill -f "incidents.exs $1 " ; sleep 1
(MIX_ENV=test timeout 7200 mix run scratch/incidents.exs $1 $2 > /tmp/$1.log 2>&1 &)
for i in $(seq 1 120); do grep -q "ready\|Error\|error" /tmp/$1.log && break; sleep 3; done
tail -1 /tmp/$1.log
