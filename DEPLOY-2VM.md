# Wdrożenie bekom na dwóch VM (Docker Swarm)

Docelowy układ (zgodnie z wymaganiem laba: warstwa aplikacji i warstwa danych na różnych hostach):

| VM | Rola w Swarmie | Kontenery |
|---|---|---|
| `vm-app` | manager | `client` (nginx + frontend, port 8080), `firewall` (host-based WAF), `app` (FastAPI, 2 repliki) |
| `vm-db` | worker | `db` (PostgreSQL 16) |

Sieci overlay: `frontend` (client ↔ firewall), `appnet` (firewall ↔ app, internal), `backend` (app ↔ db, internal).
Baza nie publikuje żadnego portu, więc jest osiągalna tylko z kontenera `app` przez sieć `backend`.

Pliki:

- `setup-node.sh` – instaluje Dockera i ustawia ufw (porty Swarma otwarte tylko dla drugiej VM),
- `deploy.sh` – linuksowy odpowiednik `deploy.ps1` (etykiety węzłów, build, sekrety, deploy, health check),
- `test-firewall.sh` – linuksowy odpowiednik `test-firewall.ps1` + sprawdzenie, że `db` i `app` są na różnych hostach.

## 1. Utworzenie dwóch VM (Windows)

**Wariant A – Multipass (Windows Pro, Hyper-V).** Obie VM trafiają do tej samej sieci „Default Switch”.

```powershell
multipass launch 24.04 --name vm-app --cpus 2 --memory 4G --disk 20G
multipass launch 24.04 --name vm-db  --cpus 1 --memory 2G --disk 10G
multipass list          # zanotuj IP obu maszyn
multipass shell vm-app  # w drugim oknie: multipass shell vm-db
```

**Wariant B – VirtualBox.** Dwie VM z Ubuntu Server 24.04, karta sieciowa 1 w trybie „NAT Network” (ta sama sieć dla obu)
lub dodatkowa karta „Host-only”, żeby z Windowsa wejść na `http://<IP vm-app>:8080`. Hostnames: `vm-app` i `vm-db`.

Uwaga: przy Hyper-V Default Switch adresy IP mogą się zmienić po restarcie Windowsa – patrz „Problemy” niżej.

## 2. Kod na obu VM

```bash
git clone https://github.com/mwijata/bekom.git && cd bekom
```

## 3. Przygotowanie węzłów

```bash
# vm-app
sudo ./setup-node.sh --role app --peer <IP_vm-db>
# vm-db
sudo ./setup-node.sh --role db  --peer <IP_vm-app>
```

## 4. Swarm

```bash
# vm-app
sudo docker swarm init --advertise-addr <IP_vm-app>
sudo docker swarm join-token worker        # skopiuj komendę "docker swarm join ..."

# vm-db
sudo docker swarm join --token SWMTKN-... <IP_vm-app>:2377

# vm-app – powinny być 2 węzły w stanie Ready
sudo docker node ls
```

## 5. Deploy (na vm-app)

```bash
sudo ./deploy.sh --db-node vm-db
```

Skrypt zapyta o hasło admina (puste = wygeneruje i pokaże raz). Na końcu wypisze, gdzie działa każdy kontener, np.:

```
bekom_client.1   -> vm-app
bekom_firewall.1 -> vm-app
bekom_app.1      -> vm-app
bekom_app.2      -> vm-app
bekom_db.1       -> vm-db
```

Obrazy aplikacji są budowane lokalnie na `vm-app`, dlatego bez rejestru wszystkie serwisy z własnymi obrazami
są przypięte do `vm-app`. `vm-db` pobiera tylko `postgres:16-alpine` z Docker Hub (potrzebny internet na VM).

## 6. Test

```bash
sudo ./test-firewall.sh --db-ip <IP_vm-db>
```

Sprawdza: health, rozmieszczenie (`db` na innym hoście niż `app`), zamknięty port 5432 z zewnątrz,
SQLi w POST → logowane (401), XSS w GET → blokowane (403), brute force → logowany. Zdarzenia WAF:
`sudo docker service logs --raw bekom_firewall`.

Z Windowsa: `http://<IP_vm-app>:8080`.

## Problemy

- **`db` wisi w stanie Pending** – `sudo docker node ls` (czy `vm-db` jest Ready) i `sudo docker node inspect vm-db --format '{{.Spec.Labels}}'` (powinno być `bekom.db:true`).
- **app nie łączy się z bazą** (`Database not ready` w `sudo docker service logs bekom_app`) – sieć overlay między VM: porty 7946/tcp+udp i 4789/udp w `sudo ufw status` na obu VM.
- **Zmieniły się IP po restarcie** – na obu VM `sudo docker swarm leave --force`, potem kroki 3–5 od nowa (~5 min). Na prezentację lepiej nie restartować hosta albo ustawić stałe IP.
- **Reset wszystkiego** – na vm-app `sudo ./deploy.sh --remove --purge`, na vm-db `sudo docker volume rm bekom_db_data`.
