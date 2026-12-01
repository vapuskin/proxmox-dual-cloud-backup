# Резервное копирование Proxmox в Google Drive и OneDrive + Обслуживание и самовосстановление хоста

Документация описывает отказоустойчивую архитектуру резервного копирования в два облака (без риска зависания `pvestatd` и серых знаков вопроса `?` в веб-интерфейсе Proxmox), автоматическое самовосстановление `apt update` при блокировке/смене IP CDN Proxmox, регулярный `fstrim`, отключение `split_lock_mitigate` и методику лечения сбойных секторов NVMe SSD.

---

## 1. Почему нельзя держать облака смонтированными через FUSE (`rclone mount`) 24/7 и как это исправлено

**Почему при постоянном `rclone mount` 24/7 в Proxmox появлялись серые знаки вопроса (`?`):**
1. **Однопоточный `pvestatd` + FUSE:** Демон `pvestatd` в Proxmox опрашивает все хранилища в одном потоке каждые 10 секунд (`statfs` / `mkdir dump`). Если облако смонтировано через FUSE (`rclone mount`), то при любом сбое интернета, VPN или DNS ядро блокирует системный вызов `pvestatd` внутри FUSE на десятки минут или часы. Весь веб-интерфейс перестаёт получать статусы и рисует `?` на всех ВМ и контейнерах.
2. **Лимиты API (Rate Limit 403):** Опрос `statfs` каждые 10 секунд генерирует 8 640 запросов `about/storageQuota` в сутки к Google Drive и OneDrive, что приводит к блокировке `403 rateLimitExceeded` на публичном `client_id` rclone.
3. **Маршрутизация IP хоста vs контейнеров:** На роутере `192.168.88.1` для самого IP хоста `192.168.88.88` закрыт прямой доступ к внешним IP (`8.8.8.8`, `1.1.1.1`), тогда как для контейнеров (`CT 100` `192.168.88.84` и др.) интернет и маршрутизация роутера работают штатно.

### Отказоустойчивая архитектура (Staging + прямая выгрузка `rclone copy`):
1. **Никакого постоянного FUSE 24/7:** Папки `/mnt/pve/gdrive-backup` и `/mnt/pve/onedrive-backup` работают как локальные буферные директории (`--is_mountpoint no`). Демон `pvestatd` опрашивает локальный SSD за **0,1 мс** и **никогда не зависнет**, даже если интернет полностью отключён на неделю.
2. **Прямая выгрузка в оба облака и автоочистка:** Когда `vzdump` делает бэкап в хранилище `gdrive-backup`, архив быстро создаётся локально в `/mnt/pve/gdrive-backup/dump`, затем hook-скрипт `/usr/local/bin/pve-dual-cloud-sync.sh` напрямую выгружает архив и лог через `rclone copy` сразу в **Google Drive** и **OneDrive**, после чего удаляет локальный временный архив, не занимая место на диске Proxmox.
3. **Автоматический выход в интернет через сетевой стек контейнера (`nsenter`):** Обёртка `/usr/local/bin/rclone` автоматически выполняет сетевые запросы через сетевой неймспейс работающего LXC-контейнера (`100`, `119`, `120` и т.д.), где маршрутизация роутера `192.168.88.1` работает штатно, без каких-либо костылей в `iptables` или изменений `/etc/resolv.conf`.
4. **Жесткие таймауты (`--contimeout 5s --timeout 15s --retries 2 --low-level-retries 4`):** Даже если во время бэкапа пропадёт интернет, `rclone` не зависнет на часы, а завершится по короткому таймауту.

---

## 2. Список всех файлов конфигурации на Proxmox (`192.168.88.88`)

| Путь на сервере | Назначение |
| :--- | :--- |
| `/usr/bin/rclone` | Оригинальный бинарный файл `rclone v1.75.2` (из официального `.deb`) |
| `/usr/local/bin/rclone` | Обёртка: запускает `rclone` через сетевой неймспейс активного LXC-контейнера (`nsenter -n`) с жёсткими таймаутами |
| `/root/.config/rclone/rclone.conf` | Конфигурационный файл с токенами `gdrive` и `onedrive` |
| `/usr/local/bin/pve-dual-cloud-sync.sh` | Hook-скрипт `vzdump`: выгружает архив и лог в Google Drive и OneDrive и очищает локальный буфер |
| `/etc/vzdump.conf` | Глобальный конфиг `vzdump` со строкой `script: /usr/local/bin/pve-dual-cloud-sync.sh` |
| `/usr/local/bin/apt-fix-proxmox-dns.sh` | Скрипт самовосстановления DNS для `download.proxmox.com` (обновляет реальный CDN IP через DoH при смене IP или Fake-IP) |
| `/etc/apt/apt.conf.d/99-force-ipv4` | Принудительный IPv4 для `apt` + хук `APT::Update::Pre-Invoke` для автообновления IP `download.proxmox.com` |
| `/etc/cron.weekly/pct-fstrim` | Еженедельный автоматический `pct fstrim` всех запущенных LXC-контейнеров для освобождения места в `local-lvm` |
| `/etc/sysctl.d/99-split-lock.conf` | Отключение `kernel.split_lock_mitigate=0` для предотвращения блокировок ядер Intel Core i3-N305 от Windows-ВМ |
| `/etc/systemd/system/rclone-gdrive.service` | Сервис монтирования Google Drive (отключён из 24/7, запускается только вручную при необходимости восстановления из GUI) |
| `/etc/systemd/system/rclone-onedrive.service` | Сервис монтирования OneDrive (отключён из 24/7, запускается только вручную при необходимости восстановления из GUI) |

---

## 3. Пошаговая настройка облачного бэкапа с нуля

### Шаг 1. Установка `rclone` и подготовка папок

```bash
apt-get update && apt-get install -y fuse3 curl python3

curl -L -o /tmp/rclone.deb https://downloads.rclone.org/rclone-current-linux-amd64.deb
dpkg -i /tmp/rclone.deb
rm -f /tmp/rclone.deb

sed -i 's/^#user_allow_other/user_allow_other/' /etc/fuse.conf

mkdir -p /mnt/pve/gdrive-backup/dump \
         /mnt/pve/onedrive-backup/dump \
         /var/cache/rclone-gdrive \
         /var/cache/rclone-onedrive \
         /root/.config/rclone
```

### Шаг 2. Обёртка `/usr/local/bin/rclone` (выход через netns контейнера + защита от зависаний)

```bash
cat << 'EOF' > /usr/local/bin/rclone
#!/bin/bash
export RCLONE_BIND=0.0.0.0

# Используем сетевой неймспейс работающего LXC-контейнера, где роутер пускает трафик в интернет
if [ "$1" != "authorize" ]; then
  for ctid in 100 119 120 112 104; do
    CT_PID=$(lxc-info -n "$ctid" -p -H 2>/dev/null || true)
    if [ -n "$CT_PID" ] && [ "$CT_PID" -gt 0 ] 2>/dev/null; then
      exec nsenter -t "$CT_PID" -n -- /usr/bin/rclone \
        --contimeout 5s --timeout 15s --retries 2 --low-level-retries 4 "$@"
    fi
  done
fi

exec /usr/bin/rclone --contimeout 5s --timeout 15s --retries 2 --low-level-retries 4 "$@"
EOF

chmod +x /usr/local/bin/rclone
```

### Шаг 3. Регистрация хранилищ в Proxmox (без блокирующего FUSE)

```bash
pvesm add dir gdrive-backup --path /mnt/pve/gdrive-backup --content backup --is_mountpoint no
pvesm add dir onedrive-backup --path /mnt/pve/onedrive-backup --content backup --is_mountpoint no
```

### Шаг 4. Hook-скрипт `/usr/local/bin/pve-dual-cloud-sync.sh`

```bash
cat << 'EOF' > /usr/local/bin/pve-dual-cloud-sync.sh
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
EOF

chmod +x /usr/local/bin/pve-dual-cloud-sync.sh

grep -q '^script:' /etc/vzdump.conf \
  && sed -i 's|^script:.*|script: /usr/local/bin/pve-dual-cloud-sync.sh|' /etc/vzdump.conf \
  || echo "script: /usr/local/bin/pve-dual-cloud-sync.sh" >> /etc/vzdump.conf
```

---

## 4. Самовосстановление `apt update` (обход Fake-IP и мёртвого IPv6)

Если роутер отдаёт для `download.proxmox.com` недоступный с хоста Fake-IP (`206.253.88.*`) или у CDN Proxmox меняется IP-адрес, а также если на бридже `vmbr1` висит IPv6 Router Advertisement без реального выхода в IPv6:

```bash
cat << 'EOF' > /usr/local/bin/apt-fix-proxmox-dns.sh
#!/bin/bash
# Проверяем доступность download.proxmox.com за 2 сек; если недоступен — обновляем его реальный IP через DoH
if ! curl -sI -m 2 http://download.proxmox.com/debian/pve/dists/trixie/InRelease >/dev/null 2>&1; then
    sed -i '/download\.proxmox\.com/d' /etc/hosts
    # Если роутер сам начал отдавать рабочий IP (например, домен добавили в байпас), /etc/hosts не нужен
    if curl -sI -m 2 http://download.proxmox.com/debian/pve/dists/trixie/InRelease >/dev/null 2>&1; then
        exit 0
    fi
    # Иначе получаем свежий реальный IP через DoH (1.1.1.1) из сетевого неймспейса контейнера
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
EOF
chmod +x /usr/local/bin/apt-fix-proxmox-dns.sh

cat << 'EOF' > /etc/apt/apt.conf.d/99-force-ipv4
Acquire::ForceIPv4 "true";
APT::Update::Pre-Invoke { "/usr/local/bin/apt-fix-proxmox-dns.sh || true"; };
EOF
```

---

## 5. Профилактика и стабильность хоста (Intel Core i3-N305 + LVM-Thin + NVMe)

### 5.1. Отключение `split_lock_mitigate` (против подвисаний CPU от Windows ВМ)
```bash
sysctl -w kernel.split_lock_mitigate=0
echo "kernel.split_lock_mitigate=0" > /etc/sysctl.d/99-split-lock.conf
```

### 5.2. Автоматический еженедельный `fstrim` контейнеров (освобождение места в `local-lvm`)
```bash
cat << 'EOF' > /etc/cron.weekly/pct-fstrim
#!/bin/bash
for ctid in $(/usr/sbin/pct list | awk 'NR>1 && $2=="running" {print $1}'); do
    /usr/sbin/pct fstrim "$ctid" >/dev/null 2>&1 || true
done
EOF
chmod +x /etc/cron.weekly/pct-fstrim
```

### 5.3. Как найти и вылечить сбойный сектор (`critical medium error` / `Unrecovered Read Error`) на NVMe
Если в `dmesg` или `smartctl -a /dev/nvme0n1` появилась ошибка `critical medium error, dev nvme0n1, sector <LBA>`:
1. **Проверить чтение сектора напрямую:**
   ```bash
   dd if=/dev/nvme0n1 of=/dev/null bs=512 skip=<LBA> count=8 iflag=direct
   ```
2. **Определить раздел и том LVM (`dmsetup table`):**
   - Вычесть стартовый сектор раздела `/dev/nvme0n1p3` (`2099200`) и смещение тома из `dmsetup table`.
   - Для `pve-root`: разделить смещение в 512-байтных секторах на `8`, чтобы получить 4КБ-блок `ext4`, затем найти файл через `debugfs -R "icheck <block>" /dev/mapper/pve-root` и `debugfs -R "ncheck <inode>" /dev/mapper/pve-root`.
   - Для `pve-data_tdata` (`local-lvm`): разделить смещение внутри `pve-data_tdata` на размер чанка (`128` секторов = `64 KiB`), снять снимок метаданных (`dmsetup message pve-data-tpool 0 reserve_metadata_snap`), найти `dev_id` и `origin_block` в `thin_dump -m /dev/mapper/pve-data_tmeta`, сопоставить `dev_id` с `ThId` в `lvs -o lv_name,thin_id pve` и найти файл внутри диска контейнера через `debugfs`.
3. **Принудительно переназначить (remap) битый сектор на резервный блок SSD:**
   Записать нули с флагом `oflag=direct` поверх сбойного 4КБ-блока и переустановить затронутый пакет / удалить старый лог:
   ```bash
   dd if=/dev/zero of=/dev/nvme0n1 bs=4096 seek=$(( <LBA> / 8 )) count=1 oflag=direct conv=notrunc
   sync
   ```
