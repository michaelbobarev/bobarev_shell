# Bobarev Shell (v3.23.0)

Bash-скрипт для базовой настройки, защиты и сетевой оптимизации Linux-серверов (Debian 12/13, Ubuntu) и одноплатников (Armbian, NanoPi R5C, Raspberry Pi, Orange Pi).

Работает с TCP BBR/FQ, Tailscale и собственным DERP, Xray-core (VLESS-XHTTP), Hysteria 2, WireGuard и Usque (MASQUE).

Рекомендованная площадка: [VPS / VDS](https://www.google.com/search?q=https%3A%2F%2Fapt.bobarev.com)

## Запуск

От имени `root`:

```bash
bash <(curl -sSL https://raw.githubusercontent.com/michaelbobarev/bobarev_shell/main/bobarev_shell.sh)
```

Флаги командной строки:

```bash
./bobarev_shell.sh --auto
./bobarev_shell.sh --audit
./bobarev_shell.sh --net-audit
./bobarev_shell.sh --backup
./bobarev_shell.sh --update
```

---

### 📸 Меню управления

![Главное меню](images/bobarev_shell_menu.jpg)

---

## Что внутри

### 1. Базовая настройка и безопасность

* Время (NTP), hostname с защитой от `cloud-init`, `unattended-upgrades`, сохранение Dual-Stack и DNS.
* Пользователь с `sudo`, SSH-ключи, смена порта, отключение паролей, `sshguard` / `fail2ban`.
* Тюнинг ядра: BBR + FQ, буферы 16 МБ, `tcp_notsent_lowat`, `tcp_mtu_probing`, форвардинг, Watchdog.
* UFW (NAT/MASQUERADE, TCPMSS, `DOCKER-USER`), zRAM (`zstd`), Swap, щадящие параметры для SSD/SD и профили CPU.

### 2. Прокси, VPN и каскады

Единый профиль VLESS-XHTTP (TLS 1.3): ссылки и QR создаются один раз, режим выхода переключается без смены ключей.

* Одиночный VPS: прямой IP, Cloudflare MASQUE (`usque`) или внешний WireGuard (`wg0`).
* Двухузловые связки: XHTTP (`stream-one`), Hysteria 2 QUIC (`pinSHA256`, `disablePathMTUDiscovery: true`) или Tailscale / Mullvad Exit Node (Dual-Stack, MTU 1280, TCPMSS 1220).
* Экспорт для клиентов: Stash YAML в stdout, ссылки Shadowrocket (`stream-one`), опциональный клиентский пресет `finalmask` (`tlshello` \~130 B, JSON и `fm=`).
* Outbound-конфиги SOCKS переведены на плоский формат `settings` (поддержка Xray-core 26.11.x и 26.12.x).

### 3. Tailscale и DERP

* Подключение узла, Exit Node, Subnet Router, `rx-udp-gro-forwarding`, веб-интерфейс и правила UFW.
* Сборка и запуск собственного `derper` (TLS 443, STUN 3478/udp) с готовым JSON для `derpMap`.

### 4. Локальный маршрутизатор (LAN / SBC)

* Шлюз на базе NanoPi R5C / Raspberry Pi: `dnsmasq`, Policy Routing, TCPMSS Clamping, восстановление маршрута после перезагрузки.

### 5. Диагностика, аудит и бэкап

* Проверка безопасности, `sysctl`, SSH/`fail2ban`, SUID и базовый тест ресурсов VPS (CPU Steal, IOPS, PSI).
* Сетевая диагностика: снимок состояния, тест пары серверов (Path MTU, MSS, MTR), мониторинг RTT/`cwnd`.
* Настройка `journald`, анализ загрузки (`systemd-analyze`), бэкап/восстановление конфигов в `.tar.gz` и выборочный сброс.

## Автор

Michael Bobarev — [bobarev.com](https://www.google.com/search?q=https%3A%2F%2Fwww.bobarev.com)