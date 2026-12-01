#!/bin/bash
# Check if download.proxmox.com is reachable on port 80 within 2 seconds; if not, refresh its real IP in /etc/hosts via DoH
if ! curl -sI -m 2 http://download.proxmox.com/debian/pve/dists/trixie/InRelease >/dev/null 2>&1; then
    sed -i '/download\.proxmox\.com/d' /etc/hosts
    if curl -sI -m 2 http://download.proxmox.com/debian/pve/dists/trixie/InRelease >/dev/null 2>&1; then
        exit 0
    fi
    for ctid in 100 119 120 112 104; do
        CT_PID=$(lxc-info -n "$ctid" -p -H 2>/dev/null || true)
        if [ -n "$CT_PID" ] && [ "$CT_PID" -gt 0 ] 2>/dev/null; then
            REAL_IP=$(nsenter -t "$CT_PID" -n -- curl -s -m 3 "https://1.1.1.1/dns-query?name=download.proxmox.com&type=A" -H "accept: application/dns-json" | python3 -c "import sys,json; d=json.load(sys.stdin); print([a['data'] for a in d.get('Answer',[]) if a['type']==1][0])" 2>/dev/null || true)
            if [ -n "$REAL_IP" ]; then
                echo "$REAL_IP download.proxmox.com" >> /etc/hosts
                break
            fi
        fi
    done
fi