#!/bin/sh

# Rootfs is read-only; persist Dropbear authorized_keys on /data.
if [ -f /data/etc/dropbear/authorized_keys ]; then
    mount --bind /data/etc/dropbear/authorized_keys /etc/dropbear/authorized_keys 2>/dev/null || true
fi

# Best effort: follow the model currently served after boot.
if [ -f /data/local-llm/set-model.sh ]; then
    sh /data/local-llm/set-model.sh --auto --no-test >/dev/null 2>&1 || true
fi

sh /data/local-llm/service.sh start
