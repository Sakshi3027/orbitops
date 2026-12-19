#!/bin/sh
# runc wrapper for hosts that refuse negative oom_score_adj (rootless docker,
# gvisor, some ci sandboxes). kubelet asks for -998 on every pod sandbox, the
# kernel says no, and nothing starts. this drops the setting from the bundle's
# config.json and hands off to the real runc. on a normal host you don't need it.
bundle=.
prev=
for a in "$@"; do
  case "$prev" in --bundle|-b) bundle=$a ;; esac
  case "$a" in --bundle=*) bundle=${a#--bundle=} ;; esac
  prev=$a
done
if [ -f "$bundle/config.json" ]; then
  sed -i 's/"oomScoreAdj":-[0-9]*/"oomScoreAdj":0/' "$bundle/config.json"
fi
exec /bin/runc.real "$@"
