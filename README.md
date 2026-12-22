# **GameDaemonDeck 7 Days to Die Docker Image**

This repository contains everything you need to build and run an automated 7 Days to Die dedicated server using Docker.

## **Requirements**

* A Linux host with Docker Engine and the Compose plugin
* **~20 GB free disk** for the server files
* **6 GB+ RAM** (8 GB recommended for an 8-player server)

## **How to Build and Run**

On your server:

```bash
git clone <this-repo> && cd gamedaemondeck-7dtd
```

Create the data directories up front and give them to your own user. Docker
creates missing bind-mount sources as **root**, which stops SteamCMD from
writing anything into them:

```bash
mkdir -p server-files server-saves && sudo chown -R "$(id -u):$(id -g)" server-files server-saves
```

Create your config file, then edit `.env`:

```bash
cp .env.example .env
```

Set:

* `ADMIN_STEAM_ID` — your Steam64 ID, if you want admin privileges
* `PUID` / `PGID` — must match the owner of the two directories above (check with `id -u` and `id -g`)

Then build and start:

```bash
docker compose up -d --build
```

The first start downloads roughly 15 GB from Steam and then generates the
world, so it can take 15–30 minutes before the server appears in the browser.
Watch it happen:

```bash
docker compose logs -f
```

## **Opening the firewall**

The container publishes these ports; they also have to be open on the VPS
firewall and in your cloud provider's security group:

| Port | Protocol | Purpose |
| :---- | :---- | :---- |
| 26900 | TCP + UDP | Game + Steam query |
| 26901 | UDP | Game traffic |
| 26902 | UDP | Game traffic |
| 8082 | TCP | Web dashboard (only if `WEB_DASHBOARD_ENABLED=true`) |
| 8081 | TCP | Telnet (reachable only once `TELNET_PASSWORD` is set) |

With `ufw`:

```bash
sudo ufw allow 26900/tcp && sudo ufw allow 26900:26902/udp
```

**Note:** Docker-published ports bypass `ufw`. To keep 8081 or 8082 private, use
your cloud provider's firewall or bind them to `127.0.0.1` in `docker-compose.yml`.

## **Configuration**

Set these in `.env`. Anything left
unset keeps the stock value from `serverconfig.xml`.

| Variable | Default | Purpose |
| :---- | :---- | :---- |
| `SERVER_NAME` | GameDaemonDeck | Name in the server browser |
| `SERVER_PASSWORD` | *(empty)* | Join password |
| `MAX_PLAYERS` | 8 | Player slots |
| `ADMIN_STEAM_ID` | *(empty)* | Steam64 ID granted permission level 0 |
| `PUID` / `PGID` | 1000 | Host user that owns the data directories |
| `SERVER_DESCRIPTION` | *(unset)* | Description in the server browser |
| `SERVER_REGION` | *(unset)* | `NorthAmericaEast`, `NorthAmericaWest`, `CentralAmerica`, `SouthAmerica`, `Europe`, `Russia`, `Asia`, `MiddleEast`, `Africa` or `Oceania` |
| `SERVER_CROSSPLAY` | *(unset)* | `true` to let console players join; needs anti-cheat on and `MAX_PLAYERS` of 8 or less |
| `GAME_WORLD` | *(unset)* | e.g. `Navezgane` or `RWG` |
| `GAME_NAME` | *(unset)* | Save game name |
| `WORLD_GEN_SEED` | *(unset)* | Seed for random world generation |
| `TELNET_ENABLED` | *(unset)* | `true` / `false`; the stock config has it on, local-only |
| `TELNET_PASSWORD` | *(unset)* | Setting this opens telnet to remote connections |
| `WEB_DASHBOARD_ENABLED` | *(unset)* | `true` to enable the web dashboard |
| `SKIP_UPDATE` | false | `true` skips the SteamCMD update on boot |
| `SERVER_BRANCH` | *(unset)* | Steam beta branch, e.g. `latest_experimental` |
| `EXTRA_ARGS` | *(unset)* | Extra flags appended to the server command line |

**Note:** the entrypoint runs SteamCMD with `validate` on every start, which
reverts hand-edits to `server-files/serverconfig.xml`. Drive settings through
the environment variables above instead — they are re-applied after each update.

**Admin on first boot:** the game creates `serveradmin.xml` the first time it
starts, so `ADMIN_STEAM_ID` is applied on the *second* start. Once the server is
up, run `docker compose restart`.

## **Troubleshooting**

**`exec /home/steam/entrypoint.sh: no such file or directory`** — the script
was committed with Windows CRLF line endings. `.gitattributes` and a `sed` step
in the Dockerfile both guard against this; rebuild with `--no-cache`.

**`steam (uid 1000) cannot write to /home/steam/7dtd`** — `PUID`/`PGID` don't
match the owner of `server-files`. Run the `chown` from the setup step above.

**`Game binary not found`** — the SteamCMD download didn't finish. Scroll up in
the logs for the SteamCMD error; usually out of disk or a Steam outage.

**Server runs but nobody can connect** — almost always the firewall. UDP 26900–26902
must be open, not just TCP.

## **How to publish this to Docker Hub (Optional)**

1. Log into Docker Hub: `docker login`
2. Build with your username: `docker build -t yourdockerusername/7dtd-server:latest .`
3. Push it: `docker push yourdockerusername/7dtd-server:latest`

Pushes to `main` also build and publish to GitHub Container Registry automatically
via `.github/workflows/docker-publish.yml`.
