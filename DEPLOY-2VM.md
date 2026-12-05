# Wdrożenie bekom na dwóch VM (Docker Swarm)

Docelowy układ (zgodnie z wymaganiem laba: warstwa aplikacji i warstwa danych na różnych hostach):

| VM | Rola w Swarmie | Kontenery |
|---|---|---|
| `vm-app` (10.0.2.10) | manager | `client` (nginx + frontend: HTTPS/TLS 1.3 na 8443, HTTP 8080 tylko przekierowuje), `firewall` (host-based WAF), `app` (FastAPI, 2 repliki) |
| `vm-db` (10.0.2.11) | worker | `db` (PostgreSQL 16) |

Ruch: przeglądarka →(HTTPS, TLS 1.3)→ `client` → `firewall` → `app` → `db`.
Sieci overlay: `frontend` (client ↔ firewall), `appnet` (firewall ↔ app, internal), `backend` (app ↔ db, internal).
Baza nie publikuje żadnego portu, więc jest osiągalna tylko z kontenera `app` przez sieć `backend`.

Pliki:

- `setup-node.sh` – instaluje Dockera i ustawia ufw (porty Swarma otwarte tylko dla drugiej VM),
- `deploy.sh` – linuksowy odpowiednik `deploy.ps1` (etykiety węzłów, build, sekrety, certyfikat TLS, deploy, health check),
- `test-firewall.sh` – testy na vm-app: TLS 1.3, blokada telnetu (reguła + logi), rozmieszczenie na hostach, SQLi / XSS / brute force,
- `test-telnet.sh` – próba zdalnego dostępu (telnet) do vm-app, uruchamiana z **innego** hosta (vm-db).

## 1. Dwie VM w VirtualBox (Windows)

1. **File → Tools → Network Manager → NAT Networks → Create**: nazwa `bekom-net`, prefiks `10.0.2.0/24`.
   Zakładka **Port Forwarding** (Host IP zawsze `127.0.0.1`, żeby VM nie były widoczne w sieci LAN):

   | Name | Host Port | Guest IP | Guest Port |
   |---|---|---|---|
   | ssh-app | 2222 | 10.0.2.10 | 22 |
   | ssh-db | 2223 | 10.0.2.11 | 22 |
   | http | 8080 | 10.0.2.10 | 8080 |
   | https | 8443 | 10.0.2.10 | 8443 |

2. Dwie VM z Ubuntu Server 24.04 (bez Unattended Installation), karta sieciowa: *NAT Network* `bekom-net`.
   `vm-app`: 2 CPU, 4 GB RAM, 25 GB; `vm-db`: 1–2 CPU, 2 GB RAM, 15 GB.
3. W instalatorze: IP ręcznie (`10.0.2.10` / `10.0.2.11`, maska `10.0.2.0/24`, brama `10.0.2.1`, DNS `10.0.2.1, 1.1.1.1`),
   dysk bez LVM, nazwa serwera **dokładnie** `vm-app` / `vm-db`, zaznaczyć OpenSSH, żadnych snapów (szczególnie nie `docker`).
4. Logowanie z PowerShella: `ssh -p 2222 user@127.0.0.1` (vm-app), `ssh -p 2223 user@127.0.0.1` (vm-db).

Jeśli VM startuje bardzo wolno (zielony żółw w pasku VirtualBoxa): wyłączyć *Integralność pamięci* w Windows
i `bcdedit /set hypervisorlaunchtype off` (PowerShell jako admin), restart.

## 2. Kod na obu VM

```bash
git clone -b linux-2vm-deploy https://github.com/mwijata/bekom.git && cd bekom
chmod +x *.sh      # po uploadzie przez stronę GitHuba pliki tracą bit wykonywalności
```

## 3. Przygotowanie węzłów

```bash
# vm-app
sudo ./setup-node.sh --role app --peer 10.0.2.11
# vm-db
sudo ./setup-node.sh --role db  --peer 10.0.2.10
```

## 4. Swarm

```bash
# vm-app
sudo docker swarm init --advertise-addr 10.0.2.10      # wypisze komendę "docker swarm join ..."

# vm-db
sudo docker swarm join --token SWMTKN-... 10.0.2.10:2377

# vm-app – 2 węzły w stanie Ready
sudo docker node ls
```

## 5. Deploy (na vm-app)

```bash
sudo ./deploy.sh --db-node vm-db
```

Przy pierwszym uruchomieniu skrypt pyta o hasło admina i generuje samopodpisany certyfikat TLS
(ECDSA P-256, 365 dni, `CA:FALSE`). Klucz prywatny istnieje tylko jako swarm secret (`bekom_tls_key`, w kontenerze
`/run/secrets/bekom_tls_key`, tryb 0400), publiczny certyfikat jest zapisywany w `tls/bekom.crt`.

Pierwszy deploy może trwać ponad 5 minut – `vm-db` pobiera obraz Postgresa. Wynik:

```
bekom_client.1   -> vm-app
bekom_firewall.1 -> vm-app
bekom_app.1      -> vm-app
bekom_app.2      -> vm-app
bekom_db.1       -> vm-db
```

## 6. Test

```bash
sudo ./test-firewall.sh --db-ip 10.0.2.11 | tee ~/test-results.txt
```

Sprawdza: TLS 1.3 działa, TLS 1.2 jest odrzucany, HTTP zwraca tylko 301 na HTTPS, nagłówek HSTS,
reguła blokująca telnet + zalogowane próby, `db` na innym hoście niż `app`, zamknięty port 5432,
SQLi w POST → logowane, XSS w GET → 403, brute force → logowany.
Zdarzenia WAF: `sudo docker service logs --raw bekom_firewall`.

### Blokada telnetu (zdalnego dostępu) do serwera aplikacyjnego

`setup-node.sh --role app` dodaje regułę `ufw deny log 23/tcp`: pakiety na port 23 są odrzucane (DROP – klient
dostaje timeout, nie dowiaduje się nawet, czy port istnieje), a każda próba nowego połączenia jest logowana
z prefiksem `[UFW BLOCK]` (limit 3/min, żeby atak nie zapchał logów). Na serwerze nie ma też żadnej usługi telnet.

Test **z vm-db** (z samego vm-app ruch idzie przez loopback i nie przechodzi przez firewall):

```bash
./test-telnet.sh 10.0.2.10          # 23/tcp → filtered (zablokowany), 8443/tcp → open
```

Logi na vm-app:

```bash
sudo journalctl -k --since "10 min ago" | grep 'DPT=23 '     # albo: sudo grep 'DPT=23 ' /var/log/ufw.log
# ... [UFW BLOCK] IN=enp0s3 ... SRC=10.0.2.11 DST=10.0.2.10 ... PROTO=TCP ... DPT=23 ... SYN
```

Z Windowsa: **`https://127.0.0.1:8443`** (przeglądarka ostrzeże o samopodpisanym certyfikacie).
Celowo IP, a nie `localhost`: serwer wysyła nagłówek HSTS, a przeglądarki nie zapamiętują HSTS dla adresów IP –
przy `localhost` (z zaufanym certyfikatem) przeglądarka wymuszałaby HTTPS dla wszystkich innych usług na `localhost`.
Żeby pokazać kłódkę bez ostrzeżenia:

```powershell
scp -P 2222 user@127.0.0.1:~/bekom/tls/bekom.crt .
# dwuklik na bekom.crt → Zainstaluj certyfikat → Bieżący użytkownik →
# "Umieść wszystkie certyfikaty w następującym magazynie" → Zaufane główne urzędy certyfikacji
```

Certyfikat ma `CA:FALSE`, więc nawet zaufany nie może podpisywać innych certyfikatów. Po projekcie warto go usunąć
(`certmgr.msc` → Zaufane główne urzędy certyfikacji → `bekom.local`).

## Aktualizacja działającego wdrożenia

```bash
cd ~/bekom && git fetch && git reset --hard origin/linux-2vm-deploy && chmod +x *.sh
sudo ./setup-node.sh --role app --peer 10.0.2.11     # tylko vm-app, jeśli doszły nowe reguły ufw
sudo ./deploy.sh --db-node vm-db
```

## Problemy

- **`db` wisi w stanie Pending** – `sudo docker node ls` (czy `vm-db` jest Ready) i `sudo docker node inspect vm-db --format '{{.Spec.Labels}}'` (powinno być `bekom.db:true`).
- **app nie łączy się z bazą** (`Database not ready` w `sudo docker service logs bekom_app`) – sieć overlay między VM: porty 7946/tcp+udp i 4789/udp w `sudo ufw status` na obu VM; na niektórych hypervisorach pomaga `sudo ethtool -K enp0s3 tx off` na obu VM.
- **`secret not found: bekom_tls_cert`** – stack wdrażany starym skryptem; uruchomić `deploy.sh`, który tworzy sekrety.
- **Nowy certyfikat** (np. inne IP) – `sudo docker stack rm bekom`, `sudo docker secret rm bekom_tls_cert bekom_tls_key`, potem `deploy.sh`.
- **Reset wszystkiego** – na vm-app `sudo ./deploy.sh --remove --purge`, na vm-db `sudo docker volume rm bekom_db_data`.
