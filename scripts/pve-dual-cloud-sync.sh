#!/bin/bash
set -e

PHASE="$1"
MODE="$2"
VMID="$3"

TARFILE="${TARFILE:-$TARGET}"

if [ "${STOREID:-}" != "gdrive-backup" ] && [[ "${TARFILE:-}" != /mnt/pve/gdrive-backup/* ]] && [[ "${LOGFILE:-}" != /mnt/pve/gdrive-backup/* ]]; then
    exit 0
fi

if [ "$PHASE" = "backup-end" ] && [ -n "$TARFILE" ] && [ -f "$TARFILE" ]; then
    echo "[pve-dual-cloud-sync] Phase backup-end: uploading $TARFILE to Google Drive (gdrive:proxmox-backups/dump) ..."
    /usr/local/bin/rclone copy "$TARFILE" gdrive:proxmox-backups/dump --config /root/.config/rclone/rclone.conf --transfers=2 -v || \
      echo "[pve-dual-cloud-sync] WARN: Upload to Google Drive failed"

    echo "[pve-dual-cloud-sync] Phase backup-end: uploading $TARFILE to OneDrive (onedrive:proxmox-backups/dump) ..."
    /usr/local/bin/rclone copy "$TARFILE" onedrive:proxmox-backups/dump --config /root/.config/rclone/rclone.conf --transfers=2 -v || \
      echo "[pve-dual-cloud-sync] WARN: Upload to OneDrive failed"

elif [ "$PHASE" = "log-end" ]; then
    if [ -n "$TARFILE" ] && [ -f "${TARFILE}.notes" ]; then
        /usr/local/bin/rclone copy "${TARFILE}.notes" gdrive:proxmox-backups/dump --config /root/.config/rclone/rclone.conf -v || true
        /usr/local/bin/rclone copy "${TARFILE}.notes" onedrive:proxmox-backups/dump --config /root/.config/rclone/rclone.conf -v || true
    fi
    if [ -n "$LOGFILE" ] && [ -f "$LOGFILE" ]; then
        echo "[pve-dual-cloud-sync] Phase log-end: uploading $LOGFILE to Google Drive & OneDrive ..."
        /usr/local/bin/rclone copy "$LOGFILE" gdrive:proxmox-backups/dump --config /root/.config/rclone/rclone.conf -v || true
        /usr/local/bin/rclone copy "$LOGFILE" onedrive:proxmox-backups/dump --config /root/.config/rclone/rclone.conf -v || true
    fi
    if ! mountpoint -q /mnt/pve/gdrive-backup && [ -n "$TARFILE" ] && [ -f "$TARFILE" ]; then
        echo "[pve-dual-cloud-sync] Cleaning up local staging archive $TARFILE ..."
        rm -f "$TARFILE" "${TARFILE}.notes" "$LOGFILE"
    fi
fi